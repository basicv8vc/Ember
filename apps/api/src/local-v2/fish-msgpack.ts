/**
 * Minimal zero-dependency MessagePack encoder/decoder tailored for Fish Audio
 * `/v1/tts/live` binary WebSocket frames (`start`, `text`, `flush`, `stop`, `audio`, `finish`).
 */

const textEncoder = new TextEncoder();
const textDecoder = new TextDecoder();

export function encodeFishMsgpack(value: unknown): Uint8Array {
  const out: number[] = [];

  function write(v: unknown): void {
    if (v === null || v === undefined) {
      out.push(0xc0);
      return;
    }
    if (typeof v === 'boolean') {
      out.push(v ? 0xc3 : 0xc2);
      return;
    }
    if (typeof v === 'number') {
      if (Number.isInteger(v) && v >= 0 && v <= 0x7f) {
        out.push(v);
      } else if (Number.isInteger(v) && v >= 0 && v <= 0xff) {
        out.push(0xcc, v);
      } else if (Number.isInteger(v) && v >= 0 && v <= 0xffff) {
        out.push(0xcd, (v >> 8) & 0xff, v & 0xff);
      } else if (Number.isInteger(v) && v >= 0 && v <= 0xffffffff) {
        out.push(0xce, (v >>> 24) & 0xff, (v >>> 16) & 0xff, (v >>> 8) & 0xff, v & 0xff);
      } else {
        const buf = new ArrayBuffer(8);
        new DataView(buf).setFloat64(0, v, false);
        const bytes = new Uint8Array(buf);
        out.push(0xcb);
        for (const b of bytes) out.push(b);
      }
      return;
    }
    if (typeof v === 'string') {
      const bytes = textEncoder.encode(v);
      if (bytes.length <= 31) {
        out.push(0xa0 | bytes.length);
      } else if (bytes.length <= 0xff) {
        out.push(0xd9, bytes.length);
      } else if (bytes.length <= 0xffff) {
        out.push(0xda, (bytes.length >> 8) & 0xff, bytes.length & 0xff);
      } else {
        out.push(
          0xdb,
          (bytes.length >>> 24) & 0xff,
          (bytes.length >>> 16) & 0xff,
          (bytes.length >>> 8) & 0xff,
          bytes.length & 0xff,
        );
      }
      for (const b of bytes) out.push(b);
      return;
    }
    if (v instanceof Uint8Array) {
      if (v.length <= 0xff) {
        out.push(0xc4, v.length);
      } else if (v.length <= 0xffff) {
        out.push(0xc5, (v.length >> 8) & 0xff, v.length & 0xff);
      } else {
        out.push(
          0xc6,
          (v.length >>> 24) & 0xff,
          (v.length >>> 16) & 0xff,
          (v.length >>> 8) & 0xff,
          v.length & 0xff,
        );
      }
      for (const b of v) out.push(b);
      return;
    }
    if (Array.isArray(v)) {
      if (v.length <= 15) {
        out.push(0x90 | v.length);
      } else {
        out.push(0xdc, (v.length >> 8) & 0xff, v.length & 0xff);
      }
      for (const item of v) write(item);
      return;
    }
    if (typeof v === 'object') {
      const entries = Object.entries(v as Record<string, unknown>).filter(
        ([, val]) => val !== undefined,
      );
      if (entries.length <= 15) {
        out.push(0x80 | entries.length);
      } else {
        out.push(0xde, (entries.length >> 8) & 0xff, entries.length & 0xff);
      }
      for (const [k, val] of entries) {
        write(k);
        write(val);
      }
      return;
    }
    out.push(0xc0);
  }

  write(value);
  return new Uint8Array(out);
}

export function decodeFishMsgpack(bytes: Uint8Array): unknown {
  const view = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
  let pos = 0;

  function ensure(n: number): void {
    if (pos + n > bytes.byteLength) {
      throw new Error('Unexpected end of MessagePack payload');
    }
  }

  function readStr(n: number): string {
    ensure(n);
    const s = textDecoder.decode(bytes.subarray(pos, pos + n));
    pos += n;
    return s;
  }

  function readBin(n: number): Uint8Array {
    ensure(n);
    const slice = bytes.slice(pos, pos + n);
    pos += n;
    return slice;
  }

  function readArr(n: number): unknown[] {
    const arr: unknown[] = [];
    for (let i = 0; i < n; i += 1) arr.push(read());
    return arr;
  }

  function readMap(n: number): Record<string, unknown> {
    const obj: Record<string, unknown> = {};
    for (let i = 0; i < n; i += 1) {
      const key = String(read());
      obj[key] = read();
    }
    return obj;
  }

  function read(): unknown {
    ensure(1);
    const b = bytes[pos++]!;
    if (b <= 0x7f) return b;
    if (b >= 0xe0) return b - 256;
    if ((b & 0xf0) === 0x80) return readMap(b & 0x0f);
    if ((b & 0xf0) === 0x90) return readArr(b & 0x0f);
    if ((b & 0xe0) === 0xa0) return readStr(b & 0x1f);

    switch (b) {
      case 0xc0:
        return null;
      case 0xc2:
        return false;
      case 0xc3:
        return true;
      case 0xc4: {
        ensure(1);
        return readBin(bytes[pos++]!);
      }
      case 0xc5: {
        ensure(2);
        const n = view.getUint16(pos, false);
        pos += 2;
        return readBin(n);
      }
      case 0xc6: {
        ensure(4);
        const n = view.getUint32(pos, false);
        pos += 4;
        return readBin(n);
      }
      case 0xca: {
        ensure(4);
        const v = view.getFloat32(pos, false);
        pos += 4;
        return v;
      }
      case 0xcb: {
        ensure(8);
        const v = view.getFloat64(pos, false);
        pos += 8;
        return v;
      }
      case 0xcc: {
        ensure(1);
        return bytes[pos++]!;
      }
      case 0xcd: {
        ensure(2);
        const v = view.getUint16(pos, false);
        pos += 2;
        return v;
      }
      case 0xce: {
        ensure(4);
        const v = view.getUint32(pos, false);
        pos += 4;
        return v;
      }
      case 0xd0: {
        ensure(1);
        const v = view.getInt8(pos);
        pos += 1;
        return v;
      }
      case 0xd1: {
        ensure(2);
        const v = view.getInt16(pos, false);
        pos += 2;
        return v;
      }
      case 0xd2: {
        ensure(4);
        const v = view.getInt32(pos, false);
        pos += 4;
        return v;
      }
      case 0xd9: {
        ensure(1);
        return readStr(bytes[pos++]!);
      }
      case 0xda: {
        ensure(2);
        const n = view.getUint16(pos, false);
        pos += 2;
        return readStr(n);
      }
      case 0xdb: {
        ensure(4);
        const n = view.getUint32(pos, false);
        pos += 4;
        return readStr(n);
      }
      case 0xdc: {
        ensure(2);
        const n = view.getUint16(pos, false);
        pos += 2;
        return readArr(n);
      }
      case 0xde: {
        ensure(2);
        const n = view.getUint16(pos, false);
        pos += 2;
        return readMap(n);
      }
      default:
        throw new Error(`Unsupported MessagePack byte: 0x${b.toString(16)}`);
    }
  }

  return read();
}
