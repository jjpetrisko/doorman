import { readFileSync, readdirSync } from 'node:fs';
import { join } from 'node:path';

const metadata = JSON.parse(readFileSync(process.argv[2], 'utf8'));
const notices = new Map();
for (const input of Object.keys(metadata.inputs)) {
    const folder = input.match(/^(.*node_modules\/(?:@[^/]+\/)?[^/]+)\//)?.[1];
    if (!folder) continue;
    const pkg = JSON.parse(readFileSync(join(folder, 'package.json'), 'utf8'));
    const id = pkg.name + '@' + pkg.version;
    if (notices.has(id)) continue;
    const files = readdirSync(folder).filter(file => /^(licen[cs]e|notice)(\.|$)/i.test(file));
    if (!files.some(file => /^licen[cs]e/i.test(file))) throw new Error('Missing license for ' + id);
    notices.set(id, files.map(file => readFileSync(join(folder, file), 'utf8')).join('\n'));
}
if (!notices.size) throw new Error('Worker build metadata has no dependencies');
for (const id of [...notices.keys()].sort()) {
    process.stdout.write(id + '\n' + notices.get(id) + '\n\n');
}
