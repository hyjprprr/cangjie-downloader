'use strict';

const fs = require('fs');
const path = require('path');

const root = path.resolve(__dirname, '..');
const src = path.join(root, 'ui-src');
const outDir = path.join(root, 'assets', 'ui');
const outFile = path.join(outDir, 'index.html');

let html = fs.readFileSync(path.join(src, 'index.html'), 'utf8');
const css = fs.readFileSync(path.join(src, 'styles.css'), 'utf8');
let js = fs.readFileSync(path.join(src, 'app.js'), 'utf8');

const dingFile = path.join(root, 'assets', 'sounds', 'download-complete.wav');
const dingUri = fs.existsSync(dingFile)
  ? 'data:audio/wav;base64,' + fs.readFileSync(dingFile).toString('base64')
  : '';
js = js.replace('__DING_DATA_URI__', () => dingUri);
if (js.includes('__DING_DATA_URI__')) {
  throw new Error('内联失败：音效占位符未被替换');
}

if (js.includes('</script>')) {
  throw new Error('app.js 内含 </script>，无法安全内联');
}

/* 用函数式替换：字符串替换里的 $$ 会被当成“字面 $”，会破坏 app.js 的 $$ 选择器 */
html = html.replace('<link rel="stylesheet" href="styles.css" />', () => `<style>\n${css}\n</style>`);
html = html.replace('<script src="app.js"></script>', () => `<script>\n${js}\n</script>`);

if (html.includes('href="styles.css"') || html.includes('src="app.js"')) {
  throw new Error('内联失败：仍存在相对资源引用');
}
if (!html.includes(js)) {
  throw new Error('内联失败：脚本内容被改写（检查 $ 替换语义）');
}

fs.mkdirSync(outDir, { recursive: true });
fs.writeFileSync(outFile, html, 'utf8');
console.log(`assets/ui/index.html 已生成 (${Buffer.byteLength(html)} bytes)`);
