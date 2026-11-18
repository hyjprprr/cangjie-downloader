#!/usr/bin/env node
// 把一组同比例 PNG 打包成 Windows ICO（Vista+ 支持 PNG 压缩条目）
// 用法：node scripts/make-ico.js out.ico 16.png 32.png 48.png 256.png
const fs = require('fs');

const [out, ...inputs] = process.argv.slice(2);
if (!out || inputs.length === 0) {
  console.error('usage: node make-ico.js <out.ico> <png...>');
  process.exit(1);
}

const images = inputs.map((file) => {
  const data = fs.readFileSync(file);
  if (data.readUInt32BE(0) !== 0x89504e47) throw new Error(`${file}: not a PNG`);
  return { data, width: data.readUInt32BE(16), height: data.readUInt32BE(20) };
});
images.sort((a, b) => a.width - b.width);

const header = Buffer.alloc(6);
header.writeUInt16LE(0, 0);
header.writeUInt16LE(1, 2);
header.writeUInt16LE(images.length, 4);

let offset = header.length + images.length * 16;
const entries = images.map((img) => {
  const entry = Buffer.alloc(16);
  entry[0] = img.width >= 256 ? 0 : img.width;
  entry[1] = img.height >= 256 ? 0 : img.height;
  entry.writeUInt16LE(1, 4);
  entry.writeUInt16LE(32, 6);
  entry.writeUInt32LE(img.data.length, 8);
  entry.writeUInt32LE(offset, 12);
  offset += img.data.length;
  return entry;
});

fs.writeFileSync(out, Buffer.concat([header, ...entries, ...images.map((i) => i.data)]));
console.log(`wrote ${out}: ${images.map((i) => `${i.width}px`).join(', ')}`);
