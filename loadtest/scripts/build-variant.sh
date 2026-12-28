#!/usr/bin/env bash
# 비교할 jar를 만든다. 운영 코드는 그대로 두고, 임시 worktree(HEAD)에서 빌드한다.
#   loadtest/scripts/build-variant.sh after    # HEAD + 작업 트리의 추적 파일 변경(git diff HEAD)
#   loadtest/scripts/build-variant.sh before   # 위 + loadtest/variants/before.patch(순번 획득을 트랜잭션 안으로 되돌린 한 줄)
#   loadtest/scripts/build-variant.sh range    # after + loadtest/variants/range.patch(순번 구간 임대 · N은 실행 때 RANGE_SIZE)
#   loadtest/scripts/build-variant.sh flow     # after + loadtest/variants/flow.patch(가입 유량 제어 · 방식은 실행 때 FLOW_* · 기본 off)
# 결과: loadtest/build/<변형>.jar · <변형>.txt(빌드 기록) · <변형>.diff(HEAD에 얹은 변경 전체)
# worktree에는 추적 파일만 있으므로 gitignore된 비밀 설정(application-prod·kakao)이 jar에 들어가지 않는다.
set -euo pipefail
cd "$(dirname "$0")/../.."

variant="${1:?변형 이름을 넘겨 주세요: before | after | range | flow}"
case "$variant" in
  before | after | range | flow) ;;
  *) echo "지원하지 않는 변형입니다: $variant (before | after | range | flow)" >&2; exit 1 ;;
esac

repo="$(pwd)"
out="$repo/loadtest/build"
work="$(mktemp -d)"
tree="$work/sharev-$variant"

cleanup() {
  git -C "$repo" worktree remove --force "$tree" > /dev/null 2>&1 || true
  rm -rf "$work"
}
trap cleanup EXIT

git worktree add --quiet --detach "$tree" HEAD

# 작업 트리의 추적 파일 변경(새 파일은 아님)을 얹는다.
git diff --binary HEAD > "$work/worktree.diff"
if [ -s "$work/worktree.diff" ]; then
  git -C "$tree" apply --whitespace=nowarn "$work/worktree.diff"
fi

if [ "$variant" != "after" ]; then
  git -C "$tree" apply "$repo/loadtest/variants/$variant.patch"
fi

# 기존 테스트 일부가 컴파일되지 않아 테스트는 뺀다(bootJar가 swagger 문서 때문에 test를 부른다).
(cd "$tree" && ./gradlew bootJar -x test --quiet --console=plain)

mkdir -p "$out"
jar="$(ls "$tree"/build/libs/*.jar | grep -v -- '-plain.jar$')"
cp "$jar" "$out/$variant.jar"
git -C "$tree" diff HEAD > "$out/$variant.diff"

{
  echo "variant=$variant"
  echo "base=$(git rev-parse HEAD)"
  echo "diff_sha256=$(shasum -a 256 "$out/$variant.diff" | cut -d' ' -f1)"
  # <변형>.diff(git diff HEAD)에는 패치가 새로 만든 파일이 빠지므로 얹은 패치 자체의 해시도 남긴다.
  if [ "$variant" != "after" ]; then
    echo "patch_sha256=$(shasum -a 256 "$repo/loadtest/variants/$variant.patch" | cut -d' ' -f1)"
  fi
  echo "built_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
} > "$out/$variant.txt"

# 비밀 설정이 jar에 없는지 확인한다.
leaked="$(unzip -Z1 "$out/$variant.jar" | grep -E 'application-(prod|kakao)\.properties' || true)"
if [ -n "$leaked" ]; then
  echo "jar에 비밀 설정이 들어갔습니다: $leaked" >&2
  rm -f "$out/$variant.jar"
  exit 1
fi

echo "built $out/$variant.jar"
cat "$out/$variant.txt"
echo "config files in jar: $(unzip -Z1 "$out/$variant.jar" | grep -E '^BOOT-INF/classes/application' | tr '\n' ' ')"
