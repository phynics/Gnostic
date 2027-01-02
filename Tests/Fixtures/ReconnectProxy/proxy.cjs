const net = require('net');
const fs = require('fs');
const path = require('path');
const dir = process.argv[2];
const upstreamPort = Number(process.argv[3] ?? 1883);
let blackhole = false;
let refuseUntil = 0; // No connection reaches the server before this time.
let accepted = 0;
let closed = 0;
let stalled = 0; // Connections that sent their first bytes and get no answer.
const sockets = new Set();
function record() {
  // Write then rename, so a reader never sees a partial file.
  const tmp = path.join(dir, 'counts.tmp');
  fs.writeFileSync(tmp, `${accepted} ${closed} ${stalled}`);
  fs.renameSync(tmp, path.join(dir, 'counts'));
}
const server = net.createServer(socket => {
  accepted++;
  sockets.add(socket);
  record();
  socket.on('error', () => {});
  socket.on('close', () => { sockets.delete(socket); closed++; record(); });
  if (Date.now() < refuseUntil) {
    socket.destroy();
    return;
  }
  if (blackhole) {
    socket.once('data', () => { stalled++; record(); });
    socket.resume();
    return;
  }
  const upstream = net.createConnection({host: '127.0.0.1', port: upstreamPort});
  upstream.on('error', () => socket.destroy());
  socket.on('close', () => upstream.destroy());
  upstream.on('close', () => socket.destroy());
  socket.pipe(upstream).pipe(socket);
});
server.listen(0, '127.0.0.1', () => fs.writeFileSync(path.join(dir, 'port'), String(server.address().port)));
setInterval(() => {
  // Cut every connection once, but keep accepting new ones. A number in the
  // file refuses new ones for that many milliseconds first.
  const drop = path.join(dir, 'drop');
  if (fs.existsSync(drop)) {
    refuseUntil = Date.now() + (Number(fs.readFileSync(drop, 'utf8')) || 0);
    fs.unlinkSync(drop);
    for (const socket of sockets) socket.destroy();
  }
  if (!blackhole && fs.existsSync(path.join(dir, 'blackhole'))) {
    blackhole = true;
    for (const socket of sockets) socket.destroy();
    fs.writeFileSync(path.join(dir, 'switched'), 'yes');
  }
}, 20);
