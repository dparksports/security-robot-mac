#!/usr/bin/env python3
"""Rebuild the missing moov atom of unfinalized AVAssetWriter MOV files (H.264).

These files contain ftyp + wide + mdat only: the writer was killed before
finishWriting() wrote the sample tables. The mdat holds AVCC-style H.264
(4-byte length-prefixed NALs, one SEI + one slice per frame at ~1 fps)
with AAC audio runs interleaved. This tool re-walks the video frames,
transplants avcC (SPS/PPS) from a good reference file written by the same
camera/encoder, and appends a video-only moov to a clone of the broken file.
Audio is dropped (frames carry burned-in wall-clock timestamps).

Usage: python3 -I repair_mov.py <reference.mov> <outdir> <broken.mov> [...]
"""
import os, re, struct, subprocess, sys

MDAT_DATA_OFFSET_ADJUST = 16  # 64-bit mdat header: size(4)+type(4)+extsize(8)
SEI_ANCHOR = re.compile(b'\x00\x00\x00.\x06\x05')  # u32 len + NAL type 6 (SEI), payload type 5
MAX_SLICE = 8_000_000
SLICE_TYPES = {1, 5}


class BitReader:
    def __init__(self, data, bitpos=0):
        self.data, self.p = data, bitpos

    def bit(self):
        b = (self.data[self.p >> 3] >> (7 - (self.p & 7))) & 1
        self.p += 1
        return b

    def bits(self, n):
        v = 0
        for _ in range(n):
            v = (v << 1) | self.bit()
        return v

    def ue(self):
        zeros = 0
        while self.bit() == 0:
            zeros += 1
            if zeros > 32:
                raise ValueError('bad ue')
        return (1 << zeros) - 1 + (self.bits(zeros) if zeros else 0)

    def se(self):
        v = self.ue()
        return (v + 1) // 2 if v % 2 else -(v // 2)


HIGH_PROFILES = {100, 110, 122, 244, 44, 83, 86, 118, 128, 138, 139, 134, 135}


def skip_scaling_list(br, size):
    for _ in range(size):
        last = 8
        next_ = 8
        while next_ != 0:
            if last != 0:
                next_ = (last + br.se() + 256) % 256
            if next_ != 0:
                last = next_
        # loop ends when next_ == 0 (per spec the delta covers remaining entries)


def sps_geometry(avcc):
    """Parse coded width/height out of the first SPS in an avcC box."""
    p = 8 + 5  # skip avcC box header, then: version, profile, compat, level, lengthSizeMinusOne
    n_sps = avcc[p] & 0x1F
    p += 1
    sps = None
    for _ in range(n_sps):
        ln = struct.unpack('>H', avcc[p:p + 2])[0]
        if sps is None:
            sps = avcc[p + 2:p + 2 + ln]
        p += 2 + ln
    if not sps:
        raise ValueError('no SPS in avcC')
    br = BitReader(sps, 8)  # skip NAL header byte
    br.bits(8)  # profile_idc
    br.bits(8)  # constraint flags
    br.bits(8)  # level_idc
    br.ue()  # sps id
    profile = sps[1]
    chroma_format_idc = 1
    if profile in HIGH_PROFILES:
        chroma_format_idc = br.ue()
        if chroma_format_idc == 3:
            br.bit()  # separate_colour_plane_flag
        br.ue()  # bit_depth_luma_minus8
        br.ue()  # bit_depth_chroma_minus8
        br.bit()  # qpprime_y_zero_transform_bypass
        if br.bit():  # seq_scaling_matrix_present
            for i in range(8 if chroma_format_idc != 3 else 12):
                if br.bit():
                    skip_scaling_list(br, 6 if i < 6 else 2)
    br.ue()  # log2_max_frame_num_minus4
    if br.ue() == 0:
        br.ue()  # log2_max_pic_order_cnt_lsb_minus4
    elif br.ue():  # delta_pic_order_always_zero_flag
        br.se()  # offset_for_non_ref_pic
        br.se()  # offset_for_top_to_bottom_field
        for _ in range(br.ue()):
            br.se()  # offset_for_ref_frame
    br.ue()  # max_num_ref_frames
    br.bit()  # gaps_in_frame_num_allowed
    w_mbs = br.ue() + 1
    h_map = br.ue() + 1
    frame_mbs_only = br.bit()
    if not frame_mbs_only:
        br.bit()  # mb_adaptive_frame_field
    br.bit()  # direct_8x8_inference
    crop_w = crop_h = 0
    if br.bit():  # frame_cropping
        cl, cr, ct, cb = br.ue(), br.ue(), br.ue(), br.ue()
        crop_unit_x = 2 if chroma_format_idc == 1 else 2 * chroma_format_idc - 2
        crop_unit_y = crop_unit_x * (2 - frame_mbs_only)
        crop_w = (cl + cr) * crop_unit_x
        crop_h = (ct + cb) * crop_unit_y
    width = w_mbs * 16 - crop_w
    height = h_map * 16 * (2 - frame_mbs_only) - crop_h
    return width, height


def parse_atom_map(f):
    """Return (mdat_hdr_pos, data_start, data_end, is_unfinalized).

    Finalized:   ... [64-bit mdat header] [payload]
    Unfinalized: ... [wide placeholder] [00000000 'mdat'] [payload]
                 (32-bit size 0 = "runs to EOF"; finishWriting patches it)
    """
    size = os.fstat(f.fileno()).st_size
    pos = 0
    unfinalized = False
    while pos + 8 <= size:
        f.seek(pos)
        hdr = f.read(8)
        n = struct.unpack('>I', hdr[:4])[0]
        kind = hdr[4:8]
        hdr_extra = 0
        if n == 1:
            n = struct.unpack('>Q', f.read(8))[0]
            hdr_extra = 8
        elif n == 0 and kind == b'mdat':
            n = size - pos          # "to EOF" convention
            unfinalized = True
        if kind == b'mdat':
            return pos, pos + 8 + hdr_extra, min(pos + n, size), unfinalized
        if n < 8:
            raise ValueError(f'bad atom at {pos}')
        pos += n
    raise ValueError('no mdat found')


def find_avcc(f):
    """Extract raw avcC box from a good file's moov (video trak)."""
    size = os.fstat(f.fileno()).st_size
    pos = 0
    stack = [(0, size)]
    while stack:
        start, end = stack.pop()
        pos = start
        while pos + 8 <= end:
            f.seek(pos)
            hdr = f.read(8)
            n = struct.unpack('>I', hdr[:4])[0]
            kind = hdr[4:8]
            hdr_len = 8
            if n == 1:
                n = struct.unpack('>Q', f.read(8))[0]
                hdr_len = 16
            elif n == 0:
                n = end - pos
            if n < hdr_len:
                break
            body_start, body_end = pos + hdr_len, pos + n
            if kind == b'avcC':
                f.seek(pos)
                return f.read(n)
            if kind in (b'moov', b'trak', b'mdia', b'minf', b'stbl'):
                stack.append((body_start, body_end))
            if kind == b'stsd':  # body = version/flags + entry_count, then child entries
                stack.append((body_start + 8, body_end))
            if kind == b'avc1':  # child boxes of the sample entry (avcC follows video sample desc)
                stack.append((body_start + 78, body_end))  # skip 78-byte VisualSampleEntry body
            pos += n
    raise ValueError('avcC not found in reference')


def walk_frames(mm, data_start, data_end):
    """Recover frames: [SEI][slice] AVCC chains; audio runs are skipped."""
    frames = []  # (abs_offset, size, is_idr)
    anomalies = []
    p = data_start
    last_end = p
    while True:
        m = SEI_ANCHOR.search(mm, p, data_end)
        if not m:
            break
        sei_off = m.start()
        sei_len = struct.unpack('>I', mm[sei_off:sei_off + 4])[0]
        if sei_len < 2 or sei_off + 4 + sei_len > data_end:
            p = sei_off + 5
            continue
        s = sei_off + 4 + sei_len
        if s + 8 > data_end:
            break
        L = struct.unpack('>I', mm[s:s + 4])[0]
        h = mm[s + 4]
        if (h & 0x80) or (h & 0x1f) not in SLICE_TYPES or not (1 <= L <= MAX_SLICE) or s + 4 + L > data_end:
            anomalies.append(sei_off)
            p = sei_off + 5
            continue
        frames.append((sei_off, 4 + sei_len + 4 + L, (h & 0x1f) == 5))
        last_end = s + 4 + L
        p = last_end
    return frames, anomalies, last_end


def box(kind, payload):
    return struct.pack('>I', len(payload) + 8) + kind + payload


def full_box(kind, version, flags, payload):
    return box(kind, bytes([version]) + flags.to_bytes(3, 'big') + payload)


def build_moov(frames, width, height, avcc, timescale=600):
    delta = timescale  # 1 fps
    n = len(frames)
    duration = n * delta
    max_off = frames[-1][0] + frames[-1][1]
    matrix = struct.pack('>9i', 0x10000, 0, 0, 0, 0x10000, 0, 0, 0, 0x40000000)

    mvhd = full_box(b'mvhd', 0, 0,
        struct.pack('>iiii', 0, 0, timescale, duration)
        + struct.pack('>i', 0x10000) + struct.pack('>hh', 0x0100, 0)
        + b'\x00' * 8  # predefined + reserved
        + matrix
        + b'\x00' * 24  # pre_defined
        + struct.pack('>i', 2))

    # sample tables
    stsz_payload = struct.pack('>II', 0, n) + b''.join(
        struct.pack('>I', s) for _, s, _ in frames)
    stss_ids = [i + 1 for i, (_, _, idr) in enumerate(frames) if idr]
    stss = full_box(b'stss', 0, 0,
        struct.pack('>I', len(stss_ids)) + b''.join(struct.pack('>I', i) for i in stss_ids)) \
        if len(stss_ids) != n else b''
    stco = full_box(('co64' if max_off > 0xFFFFFFF0 else 'stco').encode(), 0, 0,
        struct.pack('>I', n) + b''.join(
            struct.pack('>Q', off) if max_off > 0xFFFFFFF0 else struct.pack('>I', off)
            for off, _, _ in frames))
    stsd_avc1 = box(b'avc1',
        b'\x00' * 6 + struct.pack('>H', 1)  # reserved + data_reference_index
        + b'\x00' * 16  # predefined/reserved
        + struct.pack('>HH', width, height)
        + struct.pack('>II', 0x00480000, 0x00480000)  # 72 dpi
        + b'\x00' * 4 + struct.pack('>H', 1)  # reserved + frame count
        + b'\x00' * 32  # compressor name
        + struct.pack('>hH', 0x18, 0xFFFF)  # depth + pre_defined
        + avcc)
    stbl = box(b'stbl',
        full_box(b'stsd', 0, 0, struct.pack('>I', 1) + stsd_avc1)
        + full_box(b'stts', 0, 0, struct.pack('>III', 1, n, delta))
        + stss
        + full_box(b'stsc', 0, 0, struct.pack('>IIII', 1, 1, 1, 1))
        + full_box(b'stsz', 0, 0, stsz_payload)
        + stco)

    mdhd = full_box(b'mdhd', 0, 0,
        struct.pack('>iiii', 0, 0, timescale, duration)
        + struct.pack('>hh', 0x55C4, 0))  # undeveloped language 'und'
    hdlr = full_box(b'hdlr', 0, 0,
        b'\x00' * 4 + b'vide' + b'\x00' * 12 + b'VideoHandler\x00')
    vmhd = full_box(b'vmhd', 0, 1, struct.pack('>HHHH', 0, 0, 0, 0))  # graphicsmode + opcolor[3]
    dref = full_box(b'dref', 0, 0, struct.pack('>I', 1)
        + full_box(b'url ', 0, 1, b''))
    minf = box(b'minf', vmhd + box(b'dinf', dref) + stbl)
    tkhd = full_box(b'tkhd', 0, 3,
        struct.pack('>iiii', 0, 0, 1, 0)  # creation, mod, track_id, reserved
        + struct.pack('>i', duration) + b'\x00' * 8
        + struct.pack('>hh', 0, 0)  # layer + alt group
        + struct.pack('>H', 0x0100) + b'\x00' * 2  # volume (8.8 fixed) + reserved
        + matrix
        + struct.pack('>II', width << 16, height << 16))  # 16.16 fixed point
    trak = box(b'trak', tkhd + box(b'mdia', mdhd + hdlr + minf))
    return box(b'moov', mvhd + trak)


def file_in_use(path):
    try:
        out = subprocess.run(['lsof', '-F', 'n', '--', path],
                             capture_output=True, text=True, timeout=20).stdout
        return path in out
    except Exception:
        return False


def main():
    ref_path, outdir, *broken = sys.argv[1:]
    os.makedirs(outdir, exist_ok=True)
    with open(ref_path, 'rb') as f:
        avcc = find_avcc(f)
        # width/height from reference SPS is unknown here; parse later if needed.
    # Parse SPS geometry out of avcC (exp-Golomb) so tkhd/stsd match coded size.
    w, h = sps_geometry(avcc)
    print(f'reference avcC: {len(avcc)} bytes, coded {w}x{h}')

    ok = []
    for path in broken:
        name = os.path.basename(path)
        if file_in_use(path):
            print(f'SKIP {name}: file is open by a running process')
            continue
        if time.time() - os.path.getmtime(path) < 60:
            print(f'SKIP {name}: modified <60s ago (possibly still recording)')
            continue
        with open(path, 'rb') as f:
            mdat_pos, data_start, data_end, unfinalized = parse_atom_map(f)
            mm = mmap.mmap(f.fileno(), 0, access=mmap.ACCESS_READ)
            frames, anomalies, last_end = walk_frames(mm, data_start, data_end)
            fsize = os.fstat(f.fileno()).st_size
            mm.close()
        if len(frames) < 2:
            print(f'FAIL {name}: only {len(frames)} frames recovered')
            continue
        gaps_at = anomalies[:5]
        moov = build_moov(frames, w, h, avcc)
        out = os.path.join(outdir, name)
        subprocess.run(['cp', '-c', path, out], check=True)
        with open(out, 'r+b') as f:
            if unfinalized:
                # Rewrap the wide+size0 slot as a proper 64-bit mdat header that
                # covers the original payload only — the moov appended below
                # must sit *after* mdat, not inside it.
                hdr_pos = mdat_pos - 8  # the 'wide' placeholder
                f.seek(hdr_pos)
                f.write(struct.pack('>I', 1) + b'mdat'
                        + struct.pack('>Q', fsize - hdr_pos))
            f.seek(0, os.SEEK_END)
            f.write(moov)
        idrs = sum(1 for _, _, idr in frames)
        est = len(frames)  # ~1 fps (captureInterval 1.0)
        print(f'OK   {name}: {len(frames)} frames ({idrs} IDR), ~{est}s, '
              f'mdat {data_start}..{last_end}/{fsize}, '
              f'moov {len(moov)} bytes appended -> {out}')
        if gaps_at:
            print(f'     warning: {len(anomalies)} unchained SEI anchors, first at {gaps_at}')
        ok.append(out)
    print(f'{len(ok)} file(s) repaired')


if __name__ == '__main__':
    import mmap, time
    main()
