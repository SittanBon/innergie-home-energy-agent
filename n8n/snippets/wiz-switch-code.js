// Same UDP connection as the WiZ collector.
// Newer WiZ firmware switches with setState, older firmware with setPilot: try both.
const dgram = require('dgram');

function send(ip, payload, timeoutMs = 2500) {
  return new Promise((resolve) => {
    const socket = dgram.createSocket('udp4');
    let done = false;
    const finish = (value) => {
      if (done) return;
      done = true;
      clearTimeout(timer);
      try { socket.close(); } catch (e) {}
      resolve(value);
    };
    const timer = setTimeout(() => finish(null), timeoutMs);
    socket.on('message', (data) => {
      try { finish(JSON.parse(data.toString())); } catch (e) { finish(null); }
    });
    socket.on('error', () => finish(null));
    socket.send(Buffer.from(JSON.stringify(payload)), 38899, ip);
  });
}

const on = $json.action === 'on';
const tries = [];
for (const method of ['setState', 'setPilot']) {
  const payload = { id: 1, method, params: { state: on } };
  let res = await send($json.address, payload);
  if (!res) res = await send($json.address, payload);   // UDP can drop a packet: one retry
  tries.push({ method, response: res });
  if (res && res.result && res.result.success === true) {
    return { json: { ok: true, method, response: res } };
  }
}
return { json: { ok: false, tries } };
