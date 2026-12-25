// 이 저장소에서 돌릴 검사 명령. verify-before-stop.mjs(끝내기 전)와 .githooks/pre-push.mjs(push 전)가 같이 쓴다.
import fs from 'node:fs';
import path from 'node:path';

const EDGE_FUNCTION_TEST = 'supabase/functions/_shared/shared.test.ts';
const AGENT_FILE = /^(?:\.claude|\.agents|\.codex|\.githooks)\//;

const isEdgeFunction = (file) => file.startsWith('supabase/functions/') && file.endsWith('.ts');
const isFlutterInput = (file) =>
  file.endsWith('.dart') || /(?:^|\/)pubspec\.(?:yaml|lock)$/.test(file) || /^(?:assets|test)\//.test(file) || file.endsWith('.arb') || file === 'analysis_options.yaml';

export function isRecorded(file) {
  return file.endsWith('.dart') || isEdgeFunction(file);
}

export function checksFor(files, projectDir) {
  const checks = [];
  if (files.some(isFlutterInput)) {
    checks.push(
      {
        title: '포맷 — dart format --output=none --set-exit-if-changed lib',
        command: 'dart',
        args: ['format', '--output=none', '--set-exit-if-changed', 'lib'],
      },
      { title: '정적 분석 — flutter analyze', command: 'flutter', args: ['analyze'] },
      { title: '테스트 — flutter test', command: 'flutter', args: ['test', '--reporter=failures-only'] },
    );
  }
  if (files.some(isEdgeFunction) && fs.existsSync(path.join(projectDir, EDGE_FUNCTION_TEST))) {
    checks.push({
      title: `서버 계산 로직 테스트 — node --test ${EDGE_FUNCTION_TEST}`,
      command: 'node',
      args: ['--test', EDGE_FUNCTION_TEST],
    });
  }
  if (files.some((file) => AGENT_FILE.test(file))) checks.push(agentFilesCheck(projectDir));
  return checks;
}

function agentFilesCheck(projectDir) {
  const tests = ['.claude/hooks', '.githooks'].flatMap((dir) =>
    fs
      .readdirSync(path.join(projectDir, dir))
      .filter((name) => name.endsWith('.test.mjs'))
      .map((name) => `${dir}/${name}`),
  );
  return { title: '훅·스킬 사본 테스트 — node --test .claude/hooks/*.test.mjs .githooks/*.test.mjs', command: 'node', args: ['--test', ...tests] };
}
