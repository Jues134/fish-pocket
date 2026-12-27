// Packs host.mjs, the thread that lets a computer reach this phone, into one file: our own
// sources (src/) with the conversion of dsh-agent-bridge, the protocol's package and MeshCall.
// Run through scripts/build-phone-host.sh, which fetches the pinned versions.
//
//   node build.mjs <esbuild main.js> <bridge src> <node_modules> <out>
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';

const [esbuild, bridgeSource, modules, out, entry] = process.argv.slice(2);
const { build } = (await import(pathToFileURL(esbuild))).default;
const own = path.join(path.dirname(fileURLToPath(import.meta.url)), 'src');
const bridge = fs.realpathSync(bridgeSource);

// What the bridge says in Chinese only, by file: its source on the left, ours on the right.
const say = (words) => [`'${words}'`, `say('${words}')`];
const WORDS = {
  'aap/interactions.ts': [
    ['`允许执行工具「${req.toolName}」？`', "say('允许执行工具「%1」？', req.toolName)"],
    // The engine's own wording of the title, in English, under ours.
    ['[isReview ? q.question : undefined, q.detail]', '[q.detail]'],
    ['`请回答以下 ${questions.length} 个问题`', "say('请回答以下 %1 个问题', questions.length)"],
    ...['需要审批', '允许一次', '拒绝', '批准计划', '继续规划', '取消', '计划审阅', '需要确认', '需要用户输入', '请输入回答', '需要回答', '提交回答', '提交'].map(say),
  ],
  'aap/attachments.ts': [['`当前模型「${input.name}」不支持图片输入，请先切换到支持图片输入的模型。`', "say('当前模型「%1」不支持图片输入，请先切换到支持图片输入的模型。', input.name)"]],
  'aap/handler.ts': [
    ['`${completed}/${entries.length} 已完成`', "say('%1/%2 已完成', completed, entries.length)"],
    ...['请在 DeepSeek Harness 设置 → 模型中配置或登录模型提供商凭据。', 'Agent 模式只能在发送第一条消息前选择。', '在 DeepSeek Harness 中配置模型凭据', '打开 DeepSeek Harness → 设置 → 模型 配置提供商凭据', '新对话', '任务清单', '执行计划'].map(say),
  ],
  'aap/timeline.ts': [
    ['`已压缩 ${shadowedCount} 条历史记录（约 ${shadowedTokens} tokens）`', "say('已压缩 %1 条历史记录（约 %2 tokens）', shadowedCount, shadowedTokens)"],
    ['`已压缩 ${shadowedCount} 条历史记录`', "say('已压缩 %1 条历史记录', shadowedCount)"],
    ...['执行计划', '工具调用', '正在压缩上下文', '已压缩上下文', '压缩上下文失败', '压缩上下文已中断'].map(say),
  ],
  'shared/aap-codecs.ts': [["`${text.slice(0, max)}\\n…（已截断 ${excess} 个字符）`", "`${text.slice(0, max)}\\n${say('…（已截断 %1 个字符）', excess)}`"],
    ["`[附件 ${part.name || basename(part.path)}]`", "say('[附件 %1]', part.name || basename(part.path))"]],
  'host/interactions.ts': ['用户取消了问答。', '工具'].map(say),
  'host/dsh-codecs.ts': [
    ["['zh-CN', 'zh', 'en']", 'languages()'],
    say('[图片]'),
    ["`[文件 ${typeof record(value.attachment).name === 'string' ? record(value.attachment).name as string : ''}]`", "say('[文件 %1]', typeof record(value.attachment).name === 'string' ? record(value.attachment).name as string : '')"],
    say('批准这个计划并退出计划模式？'),
    ['`\\n…（共 ${view.total} 项，只列出一部分）`', "`\\n${say('…（共 %1 项，只列出一部分）', view.total)}`"],
  ],
};
// Its tables of labels, where ours go first (words.ts).
const TABLES = [
  ['PERMISSION_LABELS[locale][id]', "(labels('permissions') ?? PERMISSION_LABELS[locale])[id]"],
  ['AGENT_PRESET_LABELS[locale][preset.id]', "(labels('presets') ?? AGENT_PRESET_LABELS[locale])[preset.id]"],
  ['return SELECTION_LABELS[locale]', "return labels('selections') ?? SELECTION_LABELS[locale]"],
];

// Tells what a choice is about by its label; shows no words of its own.
const READS_LABELS = 'shared/aap-semantics.ts';

const withoutComments = (source) => source.replace(/\/\*[\s\S]*?\*\//g, '').replace(/(^|\s)\/\/.*$/gm, '');

/** One of the bridge's files with our words in it. A newer bridge that no longer matches stops the build. */
function translated(file, source) {
  const replacements = file === 'host/locale.ts' ? TABLES : WORDS[file] ?? [];
  let text = source;
  for (const [from, to] of replacements) {
    if (!text.includes(from)) throw new Error(`${file} no longer has ${from}`);
    text = text.replaceAll(from, to);
  }
  if (file !== 'host/locale.ts' && file !== READS_LABELS) {
    const left = withoutComments(text).replace(/say\('[^']*'/g, '').split('\n').find((line) => /[\u4e00-\u9fff]/.test(line));
    if (left !== undefined) throw new Error(`${file} says something new: ${left.trim()}`);
  }
  return replacements.length === 0 ? text : `import { labels, languages, say } from '@host/words.js'\n${text}`;
}

const result = await build({
  entryPoints: [entry ?? path.join(own, 'worker.ts')],
  outfile: out,
  write: false,
  bundle: true,
  platform: 'node',
  format: 'esm',
  target: 'node24',
  minifySyntax: true,
  legalComments: 'none',
  charset: 'utf8',
  metafile: true,
  logLevel: 'warning',
  tsconfigRaw: {},
  nodePaths: [modules],
  banner: { js: "// Built by scripts/build-phone-host.sh; do not edit.\nimport { createRequire as __createRequire } from 'node:module';const require=__createRequire(import.meta.url);" },
  plugins: [{
    name: 'bridge',
    setup(api) {
      api.onResolve({ filter: /^@bridge\// }, ({ path: name }) => ({ path: path.join(bridge, name.slice(8).replace(/\.js$/, '.ts')) }));
      api.onResolve({ filter: /^@host\// }, ({ path: name }) => ({ path: path.join(own, name.slice(6).replace(/\.js$/, '.ts')) }));
      // Its own way into the engine, from inside. Ours goes through the engine's local interface.
      api.onResolve({ filter: /^\.\.?\/.*(dsh-host|interaction-stream)\.js$/ }, ({ path: name, importer }) =>
        importer.startsWith(bridge) ? { path: path.join(own, name.endsWith('dsh-host.js') ? 'wire-host.ts' : 'interaction-stream.ts') } : undefined);
      api.onLoad({ filter: /\.ts$/ }, ({ path: file }) => {
        if (!file.startsWith(bridge + path.sep)) return undefined;
        const name = path.relative(bridge, file).split(path.sep).join('/');
        return { contents: translated(name, fs.readFileSync(file, 'utf8')), loader: 'ts', resolveDir: path.dirname(file) };
      });
    },
  }],
});

// The optional native parts of `ws`, which it does without; nothing else may be left outside.
const outside = Object.values(result.metafile.outputs)[0].imports.map(({ path: name }) => name)
  .filter((name) => process.getBuiltinModule(name) === undefined && !['bufferutil', 'utf-8-validate'].includes(name));
if (outside.length > 0) throw new Error(`not packed: ${outside.join(', ')}`);

// Where the sources happened to be while packing is no part of the result: the same versions
// give the same file, on any machine.
const here = (folder) => path.relative(process.cwd(), fs.realpathSync(folder)).split(path.sep).join('/') + '/';
fs.writeFileSync(out, result.outputFiles[0].text
  .replaceAll(here(bridge), 'dsh-agent-bridge/src/')
  .replaceAll(here(modules), 'node_modules/')
  .replaceAll(here(own), 'scripts/phone-host/src/'));

// The licences of what is in it, whole, beside it.
if (entry === undefined) {
  const licence = (folder) => {
    const name = fs.readdirSync(folder).find((file) => /^licen[cs]e/i.test(file));
    if (name === undefined) return 'The package names this licence and carries no text of it.';
    return fs.readFileSync(path.join(folder, name), 'utf8').trim();
  };
  const root = fs.realpathSync(modules) + path.sep;
  const packages = new Set(Object.keys(result.metafile.inputs).map((file) => path.resolve(file)).filter((file) => file.startsWith(root))
    .map((file) => file.slice(root.length).split(path.sep)).map(([first, second]) => (first.startsWith('@') ? `${first}/${second}` : first)));
  const parts = [['dsh-agent-bridge', path.dirname(bridge)], ...[...packages].sort().map((name) => [name, path.join(root, name)])].map(([name, folder]) => {
    const { version, license } = JSON.parse(fs.readFileSync(path.join(folder, 'package.json'), 'utf8'));
    return `${name} ${version} (${license})\n\n${licence(folder)}\n`;
  });
  fs.writeFileSync(path.join(path.dirname(out), 'LICENSES'), `host.mjs contains the following, each under its own licence.\n\n${parts.join(`\n${'-'.repeat(72)}\n\n`)}`);
}
