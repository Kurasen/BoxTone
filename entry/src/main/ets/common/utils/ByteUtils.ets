function buildHexTable(): string[] {
  const table: string[] = [];
  const digits: string = '0123456789ABCDEF';
  for (let i = 0; i < 256; i++) {
    table.push(digits[(i >> 4) & 0x0F] + digits[i & 0x0F]);
  }
  return table;
}

const HEX_TABLE: string[] = buildHexTable();

function hexNibble(code: number): number {
  if (code >= 48 && code <= 57) {
    return code - 48;
  }
  if (code >= 65 && code <= 70) {
    return code - 55;
  }
  if (code >= 97 && code <= 102) {
    return code - 87;
  }
  return -1;
}

/**
 * 字节工具：大小端、hex、切片、拼接
 *
 * 统一以 Uint8Array 交互。SPP 是字节流，协议层每一步都要做切片与拼接，
 * 用 Uint8Array 可以避免 number[] 在大包（64KB 音效包）上反复分配带来的拷贝开销。
 */
export class ByteUtils {
  static byteAt(bytes: Uint8Array, index: number): number {
    if (index < 0 || index >= bytes.length) {
      return 0;
    }
    return bytes[index] & 0xFF;
  }

  static toHex(bytes: Uint8Array): string {
    if (bytes.length === 0) {
      return '';
    }
    let out: string = HEX_TABLE[bytes[0] & 0xFF];
    for (let i = 1; i < bytes.length; i++) {
      out += ' ' + HEX_TABLE[bytes[i] & 0xFF];
    }
    return out;
  }

  static fromHex(text: string): Uint8Array {
    // 先算有效 hex 半字节数，避免中间正则替换与 substring 分配
    let nibbles: number = 0;
    for (let i = 0; i < text.length; i++) {
      if (text.charCodeAt(i) !== 32) {
        nibbles++;
      }
    }
    const count: number = Math.floor(nibbles / 2);
    const out: Uint8Array = new Uint8Array(count);
    let idx: number = 0;
    let high: number = -1;
    for (let i = 0; i < text.length && idx < count; i++) {
      const code: number = text.charCodeAt(i);
      if (code === 32) {
        continue;
      }
      const nib: number = hexNibble(code);
      const val: number = nib >= 0 ? nib : 0;
      if (high < 0) {
        high = val;
      } else {
        out[idx] = (high << 4) | val;
        idx++;
        high = -1;
      }
    }
    return out;
  }

  static be16(value: number): Uint8Array {
    return new Uint8Array([(value >> 8) & 0xFF, value & 0xFF]);
  }

  static be32(value: number): Uint8Array {
    return new Uint8Array([(value >>> 24) & 0xFF, (value >>> 16) & 0xFF, (value >>> 8) & 0xFF, value & 0xFF]);
  }

  /** 大端 4 字节转整数（协议里的长度/偏移都是大端） */
  static intBE(bytes: Uint8Array): number {
    return ((bytes[0] & 0xFF) * 0x1000000) + (((bytes[1] & 0xFF) << 16) | ((bytes[2] & 0xFF) << 8) |
      (bytes[3] & 0xFF));
  }

  static u16le(value: number): Uint8Array {
    return new Uint8Array([value & 0xFF, (value >> 8) & 0xFF]);
  }

  static u32le(value: number): Uint8Array {
    return new Uint8Array([value & 0xFF, (value >>> 8) & 0xFF, (value >>> 16) & 0xFF, (value >>> 24) & 0xFF]);
  }

  static concat(parts: Uint8Array[]): Uint8Array {
    let total: number = 0;
    for (let i = 0; i < parts.length; i++) {
      total += parts[i].length;
    }
    const out: Uint8Array = new Uint8Array(total);
    let at: number = 0;
    for (let i = 0; i < parts.length; i++) {
      out.set(parts[i], at);
      at += parts[i].length;
    }
    return out;
  }

  static slice(bytes: Uint8Array, start: number, end: number): Uint8Array {
    const from: number = start < 0 ? 0 : start;
    const to: number = end > bytes.length ? bytes.length : end;
    if (to <= from) {
      return new Uint8Array(0);
    }
    return bytes.slice(from, to);
  }

  static utf8(text: string): Uint8Array {
    // 每 UTF-16 码元最多 3 字节（代理对 2 码元共 4 字节 ≤ 6），按 text.length * 3 预分配足矣
    const out: Uint8Array = new Uint8Array(text.length * 3);
    let length: number = 0;
    for (let i = 0; i < text.length; i++) {
      const code: number = text.charCodeAt(i);
      if (code < 0x80) {
        out[length] = code;
        length++;
      } else if (code < 0x800) {
        out[length] = 0xC0 | (code >> 6);
        out[length + 1] = 0x80 | (code & 0x3F);
        length += 2;
      } else if (code >= 0xD800 && code <= 0xDBFF) {
        if (i + 1 < text.length) {
          const low: number = text.charCodeAt(i + 1);
          if (low >= 0xDC00 && low <= 0xDFFF) {
            const point: number = 0x10000 + (((code - 0xD800) << 10) | (low - 0xDC00));
            out[length] = 0xF0 | (point >> 18);
            out[length + 1] = 0x80 | ((point >> 12) & 0x3F);
            out[length + 2] = 0x80 | ((point >> 6) & 0x3F);
            out[length + 3] = 0x80 | (point & 0x3F);
            length += 4;
            i++;
            continue;
          }
        }
        // 孤立高代理按 U+FFFD 输出，避免编码非法 UTF-8
        out[length] = 0xEF;
        out[length + 1] = 0xBF;
        out[length + 2] = 0xBD;
        length += 3;
      } else if (code >= 0xDC00 && code <= 0xDFFF) {
        out[length] = 0xEF;
        out[length + 1] = 0xBF;
        out[length + 2] = 0xBD;
        length += 3;
      } else {
        out[length] = 0xE0 | (code >> 12);
        out[length + 1] = 0x80 | ((code >> 6) & 0x3F);
        out[length + 2] = 0x80 | (code & 0x3F);
        length += 3;
      }
    }
    return out.slice(0, length);
  }

  static toArrayBuffer(bytes: Uint8Array): ArrayBuffer {
    const buffer: ArrayBuffer = new ArrayBuffer(bytes.length);
    new Uint8Array(buffer).set(bytes);
    return buffer;
  }
}
