function toBuffer(data) {
  if (Buffer.isBuffer(data)) return data;
  if (data instanceof ArrayBuffer) return Buffer.from(data);
  if (Array.isArray(data)) return Buffer.concat(data);
  return Buffer.from(data.buffer, data.byteOffset, data.byteLength);
}

export function createInputReleaseTracker() {
  const heldKeys = new Map();
  let pointerRelease = null;
  let pointerMask = 0;

  return {
    observe(data) {
      const message = toBuffer(data);
      if (message.length === 8 && message[0] === 4) {
        const identity = `keysym:${message.readUInt32BE(4)}`;
        if (message[1]) {
          const release = Buffer.from(message);
          release[1] = 0;
          heldKeys.set(identity, release);
        } else {
          heldKeys.delete(identity);
        }
        return;
      }
      if (message.length === 12 && message[0] === 255 && message[1] === 0) {
        const identity = `qemu:${message.readUInt32BE(8)}`;
        if (message.readUInt16BE(2)) {
          const release = Buffer.from(message);
          release.writeUInt16BE(0, 2);
          heldKeys.set(identity, release);
        } else {
          heldKeys.delete(identity);
        }
        return;
      }
      if ((message.length === 6 || message.length === 7) && message[0] === 5) {
        pointerMask = message[1] & 0x7f;
        if (message.length === 7) pointerMask |= message[6] << 7;
        pointerRelease = Buffer.from([5, 0, message[2], message[3], message[4], message[5]]);
      }
    },

    releaseFrames() {
      const frames = [...heldKeys.values()];
      if (pointerMask && pointerRelease) frames.push(pointerRelease);
      return frames;
    },
  };
}
