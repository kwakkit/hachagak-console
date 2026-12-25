// 개발 서버(kwakkit-dev)에 스키마와 Edge Function 을 반영한다. 사람이 터미널에서 돌린다.
//   node scripts/apply-dev-server.mjs
// 여러 번 돌려도 된다. 이미 적용한 마이그레이션은 건너뛴다. 운영 프로젝트로는 돌지 않는다.
//
// 읽는 파일: ~/.config/kwakkit/dev-supabase.json  {"ref", "dbPassword", "cronSecret"}
// 날씨 키는 있으면 같이 넣는다: KMA_SERVICE_KEY=… AIRKOREA_SERVICE_KEY=… node scripts/apply-dev-server.mjs
import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const PRODUCTION_REF = 'xsbdwhbrrvmdmpgzjdnm';
const FUNCTIONS = ['lc-collect-forecast', 'lc-collect-mid', 'lc-collect-dust', 'lc-send-push'];

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const appRoot = path.resolve(root, '../laundrycast');
const { ref, dbPassword, cronSecret } = JSON.parse(
  fs.readFileSync(path.join(os.homedir(), '.config/kwakkit/dev-supabase.json'), 'utf8'),
);
if (!/^[a-z]{20}$/.test(ref) || ref === PRODUCTION_REF) throw new Error('dev-supabase.json 의 ref 가 개발 프로젝트가 아니다');

// 이 저장소는 운영에 link 돼 있다. 그 연결을 건드리지 않게 임시 폴더에서 개발 프로젝트에 link 한다.
const workdir = fs.mkdtempSync(path.join(os.tmpdir(), 'kwakkit-dev-'));
fs.cpSync(path.join(root, 'supabase/migrations'), path.join(workdir, 'supabase/migrations'), { recursive: true });

function supabase(title, args, cwd = workdir) {
  console.log(`\n== ${title}`);
  const { status } = spawnSync('supabase', args, {
    cwd,
    stdio: 'inherit',
    env: { ...process.env, SUPABASE_DB_PASSWORD: dbPassword },
  });
  // process.exit 로 끝내면 아래 finally 가 돌지 않아 비밀값 파일이 남는다.
  if (status !== 0) throw new Error(`멈췄다: ${title}`);
}

// 비밀값이 명령줄에 남지 않게 파일로 넘긴다.
function secretFile(name, text) {
  const file = path.join(workdir, name);
  fs.writeFileSync(file, text, { mode: 0o600 });
  return file;
}

try {
  supabase('개발 프로젝트 연결', ['link', '--project-ref', ref]);

  // 크론을 만드는 마이그레이션보다 먼저 넣어야 개발 크론이 운영 함수를 부르지 않는다.
  const vault = { lc_functions_url: `https://${ref}.supabase.co/functions/v1/`, lc_cron_secret: cronSecret };
  const statements = Object.entries(vault).map(
    ([name, value]) =>
      `select vault.create_secret('${value}', '${name}') where not exists (select 1 from vault.secrets where name = '${name}');`,
  );
  supabase('크론용 값 넣기', ['db', 'query', '--file', secretFile('vault.sql', `do $$ begin
${statements.map((statement) => statement.replace(/^select/, 'perform')).join('\n')}
end $$;
`), '--remote', '--yes']);

  supabase('스키마 적용', ['db', 'push', '--remote', '--yes']);

  const secrets = [`CRON_SECRET=${cronSecret}`];
  for (const name of ['KMA_SERVICE_KEY', 'AIRKOREA_SERVICE_KEY']) if (process.env[name]) secrets.push(`${name}=${process.env[name]}`);
  supabase('함수 비밀값 넣기', ['secrets', 'set', '--env-file', secretFile('functions.env', `${secrets.join('\n')}\n`), `--remote=${ref}`, '--yes']);
  supabase('Edge Function 배포', ['functions', 'deploy', ...FUNCTIONS, `--remote=${ref}`, '--use-api', '--no-verify-jwt', '--yes'], appRoot);
  supabase('적용된 마이그레이션', ['migration', 'list', '--remote']);
  console.log('\n끝났다. 남은 일은 docs/servers.md 의 "대시보드에서 할 것"을 본다.');
} finally {
  fs.rmSync(workdir, { recursive: true, force: true });
}
