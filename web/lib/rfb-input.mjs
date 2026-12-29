const MAX_CLIENT_MESSAGE = 1024 * 1024;

function toBuffer(data) {
  if (Buffer.isBuffer(data)) return data;
  if (data instanceof ArrayBuffer) return Buffer.from(data);
  if (Array.isArray(data)) return Buffer.concat(data);
  return Buffer.from(data.buffer, data.byteOffset, data.byteLength);
}

function messageLength(buffer) {
  switch (buffer[0]) {
    case 0:
      return 20;
    case 2:
      return buffer.length < 4 ? null : 4 + buffer.readUInt16BE(2) * 4;
    case 3:
      return 10;
    case 4:
      return 8;
    case 5:
      return buffer.length < 2 ? null : buffer[1] & 0x80 ? 7 : 6;
    case 6:
      return buffer.length < 8 ? null : 8 + Math.abs(buffer.readInt32BE(4));
    case 150:
      return 10;
    case 248:
      return buffer.length < 9 ? null : 9 + buffer[8];
    case 250:
      return 4;
    case 251:
      return buffer.length < 8 ? null : 8 + buffer[6] * 16;
    case 255:
      return buffer.length < 2 ? null : buffer[1] === 0 ? 12 : -1;
    default:
      return -1;
  }
}

export function createInputReleaseTracker(onInput = () => {}) {
  const heldKeys = new Map();
  let pending = Buffer.alloc(0);
  let stage = "version";
  let invalid = false;
  let pointerHeld = false;
  let pointerRelease = Buffer.from([5, 0, 0, 0, 0, 0]);

  function track(message) {
    if (message[0] === 4) {
      const identity = `keysym:${message.readUInt32BE(4)}`;
      if (message[1]) {
        const release = Buffer.from(message);
        release[1] = 0;
        heldKeys.set(identity, release);
      } else {
        heldKeys.delete(identity);
      }
    } else if (message[0] === 255) {
      const identity = `qemu:${message.readUInt32BE(8)}`;
      if (message.readUInt16BE(2)) {
        const release = Buffer.from(message);
        release.writeUInt16BE(0, 2);
        heldKeys.set(identity, release);
      } else {
        heldKeys.delete(identity);
      }
    } else if (message[0] === 5) {
      // Bit 7 only announces the extended button mask.
      pointerHeld = Boolean((message[1] & 0x7f) || message[6]);
      pointerRelease = Buffer.from([5, 0, message[2], message[3], message[4], message[5]]);
    } else {
      return;
    }
    onInput();
  }

  function parse() {
    while (!invalid) {
      if (stage === "version") {
        if (pending.length < 12) return;
        const version = pending.subarray(0, 12).toString("ascii");
        const match = /^RFB 003\.(003|005|007|008)\n$/.exec(version);
        if (!match) {
          invalid = true;
          return;
        }
        pending = pending.subarray(12);
        stage = Number(match[1]) <= 3 ? "client-init" : "security";
        continue;
      }
      if (stage === "security") {
        if (!pending.length) return;
        if (pending[0] !== 1) {
          invalid = true;
          return;
        }
        pending = pending.subarray(1);
        stage = "client-init";
        continue;
      }
      if (stage === "client-init") {
        if (!pending.length) return;
        if (pending[0] > 1) {
          invalid = true;
          return;
        }
        pending = pending.subarray(1);
        stage = "normal";
        continue;
      }
      if (!pending.length) return;
      const length = messageLength(pending);
      if (length === null) return;
      if (length < 0 || length > MAX_CLIENT_MESSAGE) {
        invalid = true;
        return;
      }
      if (pending.length < length) return;
      track(pending.subarray(0, length));
      pending = pending.subarray(length);
    }
  }

  return {
    observe(data) {
      if (invalid) return;
      const chunk = toBuffer(data);
      if (pending.length + chunk.length > MAX_CLIENT_MESSAGE) {
        invalid = true;
        return;
      }
      pending = pending.length ? Buffer.concat([pending, chunk]) : Buffer.from(chunk);
      parse();
    },

    renewHeld() {
      if (!invalid && (heldKeys.size || pointerHeld)) onInput();
    },

    releaseFrames() {
      if (invalid || (stage === "normal" && pending.length)) return null;
      if (stage !== "normal") return [];
      return [...heldKeys.values(), pointerRelease];
    },
  };
}
