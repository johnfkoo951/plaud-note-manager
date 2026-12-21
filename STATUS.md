# Plaud Note Manager — Development Status

마지막 업데이트: 2026-12-21

### 2026-12-21 v0.12.0 용어집 확장과 로컬 의미 검색
- [x] 파일명과 전체 내용에서 확정 표기·호칭·오류·동의어·별칭을 양방향으로 검색. 직접 일치 우선, 따옴표·제외어는 문자 그대로 유지한다. 검토 대기·한 글자·공유 별칭은 확장하지 않는다.
- [x] 전체 내용 → 「의미 검색」. QMD의 로컬 GGUF 임베딩 어댑터를 활용하되 저장소는 분리한다. 전사 및 기본 요약 구간을 코사인 유사도로 찾고 키워드 검색과 순위 결합한다. 발화 찾기에서 의미 후보의 원문을 확인한다.
- [x] 돋보기 → 「로컬 의미 색인 갱신」 또는 `search-index`로 증분 갱신. CLI `search --semantic`과 `--no-glossary`. 모델이 없으면 경고와 함께 일반 검색을 유지한다. 준비와 한계는 `docs/APP-FEATURES-AND-DESIGN.md` §5.4 참조.

### 2026-12-21 v0.11.0 제목 우선 검색과 발화 인출
- [x] 파일명·전체 내용에 공백 AND, `"구문"`, `-제외`, `-"제외 구문"`. 파일명은 일치 0건일 때만 긴 단일 단어의 오타 후보를 구분해 표시.
- [x] 전체 내용은 제목 일치 계층을 먼저 정하고 계층 안에서 BM25를 적용한다. 긴 단어와 짧은 단어가 섞여도 긴 단어로 먼저 좁힌다. CLI는 파일명 일괄 조회와 JSON `match` 추가.
- [x] 전체 내용 결과 → 「발화 찾기」에서 원문과 앞뒤 문맥 탐색, 녹음 링크·시각·화자·발화 복사, 이미 로드한 오디오를 해당 시점부터 재생. 로컬 검색이며 벡터 모델이나 외부 서비스는 추가하지 않았다.

### 2026-12-21 v0.10.1 로컬 전체 내용 검색
- [x] 앱에서 폴더·태그·사용 단계 등으로 먼저 좁힌 뒤 200건씩 표시. 결과가 더 있으면 「더 보기」. 필터 변경 시 다시 검색하고 이전 응답은 무시한다.
- [x] 앱·CLI에서 제목만 일치해도 제목에 강조 표시. 한두 글자 검색도 본문 앞부분 대신 일치한 구간을 표시한다. 분해형 한글 검색어 정규화, 앱 검색창 한글 조합 반영.
- 범위: 로컬에 캐시된 내용. 서버 검색이나 인덱스 재구축은 필요 없다.

### 2026-12-20 v0.10.0 Plaud 4.0 기능을 앱에서 (웹 번들 확인 + 실측)
- [x] 화자 이름 바꾸기를 Plaud 웹과 같게: 전사·다듬은 전사·요약 본문(이름 통째로만)·Plaud 이름 제안. `has_replaced_speaker` 는 보내지 않는다(웹은 성문 라벨링에서만). 이름 바꾸기 창에 Plaud 이름 제안, 「요약의 이름도 바꾸기」, 결과 줄. CLI `plaud-relabel --at/--no-summary/--json`, `speaker-names`, `speaker-name-delete`.
- [x] ElevenLabs(CMDS) 전사가 4.0 녹음에서 전부 실패하던 것 수정 — 오디오를 3.x `/file/temp-url` 대신 4.0 내보내기로.
- [x] 휴지통: 우클릭 「휴지통으로 이동」, 휴지통에서 「복원」·「영구 삭제…」(확인). CLI `trash`·`restore`·`purge --yes`.
- [x] 설정 › Plaud 전사 사전(Hotwords): 목록·교정 횟수, 추가·삭제, 「용어집에서 가져오기…」(미리보기 후 보내기), Plaud 화자 이름 제안 관리. 용어집 정책: 표기, `오류`는 교정 쌍, 두 글자 이상 호칭. 한 항목에는 `language` 가 필요하고 빈 오류 표기는 거절된다(-1800602).
- [x] 녹음을 열면 Plaud 의 읽지 않음 표시도 지운다(`mark-read`).
- [x] 설정의 모델 ID 가 CLI 에도 전달된다(그 전엔 CLI 기본 모델). claude-fable-5-2 · gpt-6.2-sol · grok-4.7 로 확인 후 변경. `/api-model-sync` C-5 가 앞으로 같이 올린다.
- 남은 것: 용어집 16개를 Plaud 에 보낼지(설정에서 미리보기 확인 후), Gemini CLI 행(바이너리 없음), 서버 요약 다시 만들기(`tasks/summary`)·검색·공유 링크는 아직.

### 2026-12-20 v0.9.1 앱 로그인의 24시간 계정 토큰 유지
- 증상: 12-16 앱 로그인(CLI 전용 계열 `app_mint`)이 다음 날 19:30 `-420`으로 끊김, 12-20 `auth expired` 알림. 앱 로그인 자체(30일)는 1-15까지 유효.
- 원인: 4.0 워크스페이스 계열은 그 로그인의 24시간 계정 토큰(`pld_ut`)이 끝나면 같이 끊긴다(관찰 2회, `docs/PLAUD-ACCESS-LAYERS.md` §11.2.1). 앱은 계정 토큰을 갱신하지 않았고, 숨은 복구는 전역 도메인으로 계정 갱신을 시도하고 페이지의 자체 갱신과 경합했다.
- [x] 앱이 계정 토큰 만료 12시간 전에 숨은 WebView로 갱신하고 그 밑에서 CLI 계열을 새로 발급(`AuthRecoveryPolicy.shouldRenewAccountToken`). 시험용 `defaults write com.cmdspace.PlaudNoteManager PlaudAccountTokenRenewLeadHours <h>`.
- [x] 복구 스크립트: 계정 갱신은 저장된 지역 도메인(`api-apne1`)으로, `-302` 지역 전환 1회 추종, 만료된 계정 토큰은 페이지 갱신을 먼저 기다림.
- [x] 30일 로그인이 유효한데 숨은 복구가 "로그인 필요"로 끝나면 두 번 재시도 후에만 로그인 창 요청.
- [x] 인증 저널 `data/auth_journal.jsonl`(토큰은 8자 지문만) — `plaud auth-journal`, 앱 단계는 `plaud auth-log`.
- 남은 것: 다음 갱신 주기에 저널로 유지 갱신 동작 확인.

### 2026-12-15 v0.9.0 Plaud 4.0 인증 내구성 (기획 `docs/PLAN-v0.9.md`, gpt-6.3-astra)
- 증상: 툴바 `auth` 빨강. 원인은 녹음 API가 아니라 인증 수명주기 — 앱 계정 세션이 30일 고정 기한(11-13 → 12-13)으로 끝났고, 그 전에 CLI와 웹 페이지가 같은 갱신 계열을 나눠 쥔 탓에 계열이 폐기(`-420`)된 것으로 보인다. 근거는 `docs/PLAUD-ACCESS-LAYERS.md` §11.2.1.
- [x] 로그인·숨은 복구가 CLI 전용 계열을 발급(웹 저장소 mirror 제거, 실패 시 웹 쌍으로 대체), 갱신 토큰 JWT `exp`를 고정 계열 만료로 사용.
- [x] 계정 세션 기한 수집(`pld_urt` 쿠키 만료만) → `plaud auth-session`, `auth --json`의 `account_session_state`·`reauth_recommended`·`proactive_mint_due`, 툴바 `로그인 D-N`/`앱 로그인 없음`, 계열 D-3 선제 발급.
- [x] 4.0 범위 헤더(`X-Scope-Type/Id`, `X-Timezone-IANA`), `plaud sync`가 녹음·신규·휴지통 수 표시.
- [x] `plaud hotwords-diff` — 용어집 ↔ Plaud Hotwords 읽기 전용 비교. 항목별 후보 정책(`core/hotwords.py::hotword_candidates`)은 사용자 결정 TODO.
- 남은 것: **앱 안 로그인 1회**(이메일 코드)로 CLI 전용 계열 무장 후 실측(발급 쌍 ≠ 웹 쌍, 다음 날 갱신 유지). 이후 P0-05·P1-02·P1-04·P2-01B(Hotwords 등록).

### 2026-10-26 최종본 하나로 · 화자 일괄 지정 · 용어집 루프
- [x] "듀얼"과 슬롯 "Integrated"를 **최종본** 하나로: 같은 입력(`collect_inputs` + 용어집·로스터), 최종본 탭에서 모델별 최종본 선택.
- [x] `plaud relabel <id> A=B …` — CMDS 전사 + 모든 최종본 파일의 화자 라벨을 동시에 교체(맞바꾸기 가능, 모델 호출 없음). placeholder는 본문에서도, 실명은 발화 귀속 위치에서만 바꾼다.
- [x] 앱 화자 바(최종본·CMDS 탭): Plaud·CMDS 타임라인 겹침 + AI 제안으로 이름 추천을 미리 채우고 한 번에 적용, 이후에도 수정. 구간별 지정은 접어 둠.
- [x] 용어집 노트(기본 `50. Assets/53. Transcription Context/cmds-glossary.md`) — 최종본·화자 추천 프롬프트에 주입, 최종본 뒤 새 이름·용어를 「검토 대기」에 덧붙이는 루프(`glossary-harvest`, 녹음당 1회). 설정 › 용어집에서 경로·자동 갱신.
- 남은 것: `SpeakerRecommender.prefill` 규칙(신뢰도 하한·소스 우선순위·이름 충돌) 확정, 발화 한 줄 단위 화자 변경.


### 2026-10-13 백로그 A–J 라운드 (OpenRig 팀)
`docs/BACKLOG.md` A–J를 OpenRig 리그(Claude 빌더 2 + Codex 리뷰어 1)로 처리. 모든 태스크는 정확한
커밋 단위로 독립 리뷰 PASS 후 통합했고, 전체 diff를 서로 다른 두 모델로 다시 리뷰해 교차 결함을 추가 수정.
- [x] 템플릿 계약: front matter `kind`(summary·integrated·internal)·`deprecated`·`replaced_by`, Python·Swift 동일 해석, 잘못된 kind는 모델 호출 전에 거부, `templates`/`template-show --json`·원문 그대로 출력 (A1, F).
- [x] 설정 › Templates 읽기 전용 보기, 슬롯은 템플릿 kind대로 열리고 Generate All도 kind별 실행 (A1, F).
- [x] `cmds-*` 템플릿 deprecated(새 슬롯 선택지에서 숨김), summarize 기본값 `note-general` (D, E).
- [x] 화자 이름은 쉼표로만 분리·NFC 정규화·자리표시자 제외 (B).
- [x] 위키는 `vault-compose --to wiki`(수집 목적 필수)로만; `vault-send`는 위키로 떨어지는 모든 대상을 거절 (C). 앱에 템플릿 작성 시트 (A2).
- [x] 같은 녹음 재전송 시 기본 "묻기"(열기·덮어쓰기·새로·취소), 위키는 덮어쓰기 불가, 소유권은 노트 자신의 식별자로만 판정·이해 못 하는 front matter는 주장 안 함 (G).
- [x] 모델 호출 실패 사유를 호출 지점별로 기록·표시(프롬프트·키는 저장하지 않음) (J).
- [x] 관련 노트 링크는 실제 목적지 볼트 안에서만, 위키도 인덱싱·시간당 자동 갱신 (H).
- [x] `vault_lint` 조건식 명시화, ruff format 기준선 (I).
- 남은 것: K(Gemini 무료 티어 차단)는 외부 요인. dual-send 중복·legacy `plaud obsidian`·meeting-note 덮어쓰기는 G 범위 밖.
- 이 라운드 이전에 빌드된 앱은 새 CLI와 함께 쓰면 위키 전송(`wiki_unsupported`)·재전송(`duplicate`)·요약 모드 `default` 슬롯(`bad_template`)에서 막힌다 — 같은 커밋으로 앱을 다시 빌드해 설치.

### 2026-09-22 대화 중심 워크스페이스
- [x] 카드별 실행 작업 스피너·이름·병렬 슬롯 수 표시.
- [x] 앱 듀얼 전사는 이름 미확정이어도 통합 전사본·요약까지 자동 진행. 이름 수정은 선택, 볼트 전송은 별도.
- [x] 이름 수정 후 통합 재생성 및 실패 재시도, 최종 산출물 존재 검사.
- [x] 카드 우클릭 사용 단계 메뉴, Inspector와 공통 상태 변경 규칙.
- [x] 중앙 헤더를 제목·일시·길이로 축소, 부수정보는 우측 정보·정리 탭으로 이동.
- [x] 우측 정보·정리 / AI 작업 탭 및 독립 스크롤, 생성 버튼 중복 제거.
- [x] 화자 확인 sheet/관찰을 DetailView로 이동하여 사이드바 숨김과 독립 유지.


### 2026-09-20 지식 활용 단계 UI
- [x] 기존 DB 5개 상태를 보존하면서 미사용 + 준비 / 집중 사용중 / 사용 완료로 표시.
- [x] 카드에 단계 전용 배지·레일, 검색창 아래 다중 선택 필터(파일명/FTS 공통).
- [x] 날짜·숫자 태그 기본 접기, 키워드 우선 정렬, 검색·고정 예외와 포함 토글.
- [x] 그룹 매핑·복수 선택·태그 패턴·중첩 검색 회귀 테스트 추가.


> **v0.8 (2026-09-03)**: 자동 폴더링 v2 + CMDS 프론트매터 정합 + LLM OAuth 4사
> (`docs/PLAN-v0.8.md` — 점검 레포트 겸 명세). ① 분류 = 규칙 → 약한 판정만
> **LLM 중재**(닫힌 폴더 메뉴, `core/auto_folder.py`, `plaud classify --llm`),
> taxonomy 규칙에 `cmds`/`index`/`vault_dest` (`plaud taxonomy-upgrade`),
> ② 볼트 노트 프론트매터를 `core/frontmatter.py` 하나로 — 필수 7필드 +
> `model/effort` + `CMDS:`/`index:` + `keywords`/`related`(실존 노트만 위키링크),
> ③ `core/llm_auth.py` + `plaud llm-auth` + 앱 Settings › LLM OAuth login —
> Claude/ChatGPT/Gemini/Grok 모두 CLI 구독 OAuth 기본(API 키 env는 자식에서 제거),
> ④ 결함 수정: 테스트가 실제 `codex`를 스폰하던 문제(conftest 가드),
> `classify --apply`의 usage_status 강등, 신뢰도 이중 계산, Gemini `-p` 플래그.
> 후속(§7) 같은 날 완료: 회의록 빌더 통일 · 수동 태그 우선 · 위키 `mainVaultRelated` ·
> `plaud vault-base`(Bases 뷰) · `plaud vault-lint --fix` · 앱 차점 폴더 드롭다운.
> 공유용 배포판은 별도 레포 `~/DEV/plaud-note-manager-community` (0.2.1, AI/볼트 제외 제한판).

> **인증 무인화 (2026-08-17)**: 반복되던 "또 만료" 문제의 근인은 headless
> refresh가 한 번도 부트스트랩되지 않은 상태(`auto_refresh: not_bootstrapped`)로
> 24h 토큰만 쓰고 있었던 것. 이제 (1) 워크스페이스 refresh 토큰을 무장해
> 만료 6h 전 자동 갱신되고, (2) `plaud auth-recover`에 **chrome-disk 드라이버**를
> 추가해 Chrome localStorage LevelDB를 읽기 전용 파싱 — 브라우저 실행·설정·로그인
> 프롬프트 없이 무인 복구한다 (사다리: chrome-disk → chrome AppleScript → cmux →
> Auth 시트, 각 단계 bootstrap 검증 후 실패 시 다음 단계로), (3) 앱이 만료를
> 감지하면 배너 대신 **먼저 스스로 복구**한다 (`selfHealAuthIfNeeded`).

> **v0.7 (2026-08-15)**: 듀얼 전사 원클릭 파이프라인 + Reuse 메타데이터
> (`docs/PLAN-v0.7.md`, S1–S5 완주 · 실녹음 E2E 검증) —
> `plaud dual <id>` 상태 머신 (transcribe → 실명 제안/확인 ⏸ → Plaud×CMDS
> 교차분석 → 메타데이터 → 볼트 08-1. Plaud 레인 착륙), 화자 실명은 볼트
> Transcription Context(로스터+오인식 교정표) 주입 LLM 제안 + 앱 확인 시트,
> 콘텐츠 재사용 체크는 `note_reuse` (채널×flagged/drafted/published,
> `plaud reuse` / `reuse-query`, 앱 체크칩, 볼트 frontmatter `reuse-channels`).

> **v0.6 (2026-08-15)**: `docs/PLAN-v0.6.md`의 M1–M3 구현 완료 —
> ① 메타데이터 기본 모델을 GPT(Codex CLI 구독 인증)로 분리
> (`metadata_model`, `plaud config-metadata-model`, 앱 Settings › Metadata 피커),
> ② sync 후 자동 메타데이터 생성 (`auto_metadata` 기본 on,
> `plaud metadata-auto [--backfill]`, sync-content 훅 + 앱 sync 연동,
> 소스 해시 멱등 + 실패 백오프, 폴더는 제안만),
> ③ Tier-1 인증 자동 복구 `plaud auth-recover` (cmux 브라우저의 살아있는
> web.plaud.ai 세션에서 workspaceList 재수확 → ws-bootstrap 재가동,
> 비밀번호 입력 없음; 앱 Auth 시트 "Recover Now" 버튼).
> 기본 창 크기 1608×854 (14" MBP 실측 비율).

Plaud Cloud 녹음을 native macOS 앱 + Python CLI 한 쌍으로 관리하고,
CMDS 자체 전사(ElevenLabs Scribe) + 다중 모델(Claude/Codex/Gemini/Grok)
요약을 결합해 Obsidian으로 보내는 통합 워크스페이스.

---

## 0. Current Handoff (Multi-Session)

여러 Codex/Claude 세션에서 같은 작업을 이어갈 수 있으므로, 새 세션은 먼저
이 섹션과 Git 상태를 확인한다.

### 현재 GitHub / 로컬 상태
- 기본 브랜치: `main`
- 원격: `origin = https://github.com/johnfkoo951/plaud-note-manager.git`
- 현재 HEAD는 새 세션에서 `git log --oneline -5`로 확인한다.
- main에 머지 완료된 PR (역사용 — 자세한 내역은 `docs/REQUESTS.md` 참고):
  - PR #1 `Harden integrated summaries` → `21d6234`
  - PR #2 `Update SwiftUI onChange handlers` → `47d0891`
  - PR #3 `Document multi-session handoff state` → `5cb26fa`
  - PR #4 `Package macOS app bundle` → `6a0e241`
  - PR #5 `Fix record detail layout` → `5ab4a2d`
  - PR #6 `Remove uv env fallback` → `0fcb279`
  - PR #7 `Disable app state restoration` → `518b2d3`
  - PR #8 `Add stable note metadata and tags` → `3dc46f5`
  - PR #10 `Add recording taxonomy and work sidebar` → `e4fb47e`
    (녹음 taxonomy + Work sidebar + classification SSOT,
    AI summary 모델 프리셋 `e78adcd` 포함하여 main에 머지 완료)
- 현재 main은 위 작업을 모두 포함한다. taxonomy/모델 프리셋 작업은 더 이상 대기
  브랜치가 아니라 머지된 상태이며, 새 작업은 main에서 분기한다.
- 새 세션 시작 체크:
  ```bash
  cd ~/DEV/plaud-note-manager
  git status --short --branch
  git log --oneline -10
  ```

### 현재 실행 상태
- SwiftPM debug 앱 실행 파일:
  `~/DEV/plaud-note-manager/app/.build/arm64-apple-macosx/debug/PlaudNoteApp`
- 패키징된 앱 배포 위치:
  `/Applications/Plaud Note Manager.app`
- 기본 앱 아이콘 소스:
  `app/Resources/AppIcon.png`
- 앱 패키징/배포 명령:
  ```bash
  scripts/package-macos-app.sh
  open "/Applications/Plaud Note Manager.app"
  ```
- PID는 세션/재실행마다 바뀌므로 새 세션에서는 반드시 확인:
  ```bash
  pgrep -fl PlaudNoteApp || true
  open -n "/Applications/Plaud Note Manager.app"
  ```

### 품질 게이트
현재 기준으로 모두 통과:
```bash
uv run pytest
uv run ruff check core cli tests
uv run ruff format --check core cli tests
swift build --package-path app
```

### 다음 세션에서 바로 이어갈 일
1. `codex/web-login-auth` 브랜치 — Plaud Web Login 인증 기능 구현 + 하드닝 완료
   (앱 Auth 버튼 → "Authenticate with Plaud" 시트, CLI `auth` / `refresh-auth` /
   `web-auth`, validate-before-write, `.env` 0600). 다음 작업: main으로 머지.
2. taxonomy/모델 프리셋이 main에 머지된 상태이므로:
   - `core/classification.py` taxonomy를 실데이터에 한 번 더 돌려 라우팅 정합성 확인
     (`plaud folder-plan` → `plaud classify --apply`).
   - 앱 Metadata bar에서 `usage_status` 변경이 즉시 DB와 UI에 반영되는지 한 번
     end-to-end 확인.
3. `improve/v0.3-ux` 브랜치 — status 재정의 + P0 UX 4종 완료. 리뷰 후
   codex/web-login-auth(또는 main)로 머지.
4. agent 자동 루프 — 선행 조건이었던 진행률 데이터(`plaud status --json`)가
   준비됨. launchd/cron 루프 설계 가능.

### 세션 충돌 방지 규칙
- 작업 전 항상 `git status --short --branch`와 `git pull --ff-only` 확인.
- 다른 세션이 앱을 띄웠을 수 있으므로 앱 재실행 전 `pgrep -fl PlaudNoteApp` 확인.
- `data/`, `.env`, `.venv`, `.build`는 Git ignore 대상이다. 실데이터를 커밋하지 않는다.
- 앱을 수정하거나 새로 만들면 `scripts/package-macos-app.sh`로 `.app` 번들을 만들고
  `/Applications`에 배포한다.
- 통합 결과물 파싱은 `core.integrate.split_integrated`가 SSOT다. CLI에서 별도 파싱을
  다시 만들지 않는다.
- Swift 앱은 Python CLI를 subprocess로 호출한다. CLI 실패는 `lastCommandError`
  alert로 표면화되어야 한다.
- AI Summary 모델 프리셋을 수정하거나 앱을 업데이트할 때는 항상 Obsidian 볼트의
  `<your-obsidian-vault>/40. Docs/49. API Information`
  문서를 먼저 확인한다 (볼트 경로는 `PLAUD_OBSIDIAN_VAULT`로 설정).
  `core/model_registry.py`와 Swift `Database.loadModelPresets()`
  모두 이 경로를 SOTA 모델 source of truth로 사용한다.
- 녹음 폴더 분류 기준은 `core/classification.py`가 SSOT다. Obsidian 볼트의
  분류 체계 문맥을 기준으로 Plaud 폴더와
  `usage_status`를 함께 관리한다.

---

## 1. Architecture

```
plaud-note-manager/
├── core/                     공유 Python 라이브러리
│   ├── client.py             Plaud Cloud HTTP 클라이언트 (auth, files, folders, content, audio)
│   ├── transcribe.py         ElevenLabs Scribe STT 파이프라인 (diarize + segment grouping)
│   ├── summarize.py          Multi-model 추론 (CLI / API 두 모드)
│   ├── model_registry.py     CMDS API Information 기반 SOTA model preset 로더
│   ├── classification.py     녹음 분류 taxonomy + Plaud folder routing 규칙 (+ cmds/index/vault_dest, lazy reload)
│   ├── auto_folder.py        규칙이 약할 때만 LLM 중재 (닫힌 폴더 메뉴, templates/classify.md)
│   ├── frontmatter.py        CMDS frontmatter-standard 준수 빌더 (vault_send · dual_vault 공용)
│   ├── llm_auth.py           Claude/Codex/Gemini/Grok CLI OAuth 로그인 상태 조회 + 로그인 실행
│   ├── metadata.py           stable Plaud id 기반 note metadata, tags, vault meeting 생성
│   ├── tags.py               Obsidian-style tag normalization (# 제거, 공백 hyphen)
│   ├── disclosure.py         progressive-disclosure 쿼리 API (L0 peek → L3 deep, 각 층 superset)
│   ├── locator.py            로컬 Plaud 데이터 canonical resource locator (plaud:// URI enumerate/read)
│   ├── vault_index.py        Obsidian vault 인덱싱 — 키워드를 실제 노트로 resolve (incremental mtime scan)
│   ├── templates.py          프롬프트 템플릿 로딩 (frontmatter + placeholder render)
│   ├── slots.py              요약 슬롯 (name + provider + model_id + template)
│   ├── app_config.py         data/config.json (backends · model ids · path overrides)
│   ├── paths.py              표준 경로 + override 처리
│   ├── storage.py            SQLite 메타/캐시 (WAL 모드, files/folders/content/cmds_transcripts/speakers/note_metadata/note_tags/note_references)
│   ├── models.py             Pydantic 도메인 모델
│   ├── auth_status.py        .env JWT 검사 — 오프라인 만료 카운트다운 + 선택적 live 검증 (tri-state)
│   ├── refresh_auth.py       클립보드/stdin의 Plaud cURL 파싱 → .env 갱신 (0600, PLAUD_ENV_FILE 존중)
│   ├── web_auth.py           앱 Web Login 캡쳐 JSON import — live 검증 후 .env 기록 (validate-before-write)
│   └── config.py             .env 로딩 (Plaud API credentials)
├── cli/main.py               typer CLI: ~70개 명령어
├── skill/SKILL.md            Claude Code skill (CLI 호출 래퍼)
├── agent/AGENT.md            자율 에이전트 정의 (배치 처리용)
├── templates/                프롬프트 템플릿 (default / meeting / lecture / integrated / metadata / vault-meeting-note / cmds-meeting / cmds-lecture / cmds-coaching)
├── data/
│   ├── plaud.db              SQLite (WAL)
│   ├── config.json           백엔드 + 경로 설정
│   ├── slots.json            요약 슬롯 리스트
│   ├── transcripts/{id}/     전사본 (plaud.* / cmds.*)
│   ├── summaries/{id}/       단일-소스 요약 ({model}__{template}.md)
│   └── integrated/{id}/      통합 결과 ({model}__{template}.{,.summary,.transcript}.md)
└── app/                      SwiftUI macOS 14+ executable (SwiftPM + GRDB)
    └── Sources/PlaudNoteApp/
        ├── PlaudNoteApp.swift    @main, NSApplication 활성화
        ├── ContentView.swift     NavigationSplitView (Sidebar / List / Detail) + Settings sheet
        ├── Database.swift        GRDB read/write pool, view models, 파일 system helpers
        ├── FileStore.swift       @MainActor ObservableObject, CLI bridge, 30s polling
        ├── FileStore+Auth.swift  Web Login 캡쳐 → `plaud web-auth --stdin` CLI 브리지
        ├── PlaudAuthSheet.swift  "Authenticate with Plaud" 시트 (browser cURL import 기본 · embedded fallback)
        ├── PlaudWebLoginView.swift    WKWebView embedded Web Login (fallback 경로)
        ├── PlaudWebLoginScript.swift  로그인 페이지 주입 JS — api-apne1.plaud.ai 요청 헤더 캡쳐
        └── PlaudWebAuthCapture.swift  캡쳐 페이로드 모델 (web-auth JSON 계약과 1:1)
```

### 데이터 흐름

```
Plaud Cloud
    │ (api-apne1.plaud.ai, JWT auth in .env)
    ▼
Python core ─── SQLite (data/plaud.db, WAL)
    │              ▲
    │              │ 양방향 read/write
    ▼              │
markdown files   Swift app (GRDB)
(transcripts/, summaries/, integrated/)
```

- Swift는 SQLite로 사이드바·리스트·캐시된 컨텐츠를 읽고, 변경 시 즉시 reload.
- 모든 쓰기는 Swift가 즉시 SQLite에 반영(낙관적) + 백그라운드 Python CLI 호출로 서버 동기화.
- AI 결과물(전사/요약)은 markdown 파일로 디스크에 저장 — CLI/Obsidian/Claude Code에서 직접 접근 가능한 single source of truth.

---

## 2. 완료된 기능

### 2026-06-15 v0.5.1 — 빈 캐시 버그 수정 · 행 밀도 · 기술 사양서
- [x] **빈 캐시(stale) 버그 수정** — Plaud 처리 완료 전 캐시되어 '내용 없음'으로
      굳던 문제. `FileContent.is_empty` 도입, `save_content`가 빈 결과 미저장(폴더는
      동기화). `storage.delete_empty_content()` + CLI `prune-empty-cache [--refetch]`로
      기존 stale 정리(실DB 72→0). 앱 요약 빈-상태에 "Plaud에서 다시 받아오기" 버튼.
- [x] **행 밀도 옵션** — 2줄(조밀)/3줄(여유) 선택(메타 1줄로 압축, 제목만 ≤2줄,
      폰트 동일). 검색창 옆 메뉴, @AppStorage 영속.
- [x] **상태 점 hasContent 기준** — 전사본만 있고 요약 없는 파일이 빨강으로 잘못
      뜨던 것 수정(요약 캐시 → 전사본 캐시 기준).
- [x] **기술 사양서** `docs/SPEC.md` — SQLite(plaud.db, WAL) 단일 DB 스키마/인덱스/
      FTS5/볼트 인덱스/데이터 흐름 정리.

### 2026-06-14 v0.5 업그레이드 — 전체내용 검색 · 태그 뷰 · 상태 점 재설계
- [x] **전체 내용 검색** — `recording_fts` FTS5(trigram) 인덱스로 제목·전사본·요약
      전문 검색 (한국어 부분 일치 OK, <5ms). 2글자 등 짧은 검색어는 LIKE 폴백.
      검색창에 **파일명 / 전체내용** 스코프 토글, 250ms 디바운스, FTS 관련도순
      정렬 + 매치 스니펫(« » 하이라이트) 표시. 현재 사이드바 선택 내에서 검색.
      `save_content`가 인덱스 자동 동기화. CLI `search` / `search-reindex`.
- [x] **태그 뷰** — 좌측 Tags 섹션에 정렬(빈도 ⇄ 알파벳) + **중첩 토글**
      (`parent/child` 트리, 부모는 하위 합산 카운트·접기/펴기). 핀 고정은 상단 유지.
      Obsidian 태그 패널 방식 참고.
- [x] **상태 점 재설계** — Generated 배지 제거, 왼쪽 점에 단계 표현: 빨강=데이터
      미수신(전송만) · 초록=전사 완료·안읽음 · 회색=읽음 · 골드별=즐겨찾기.
      `hasContent`(전사본 캐시) 기준이라 요약 없는 전사본도 올바르게 표시.
- [x] **사용 상태 위계 컬러** — Not Used(회색)→Metadata Ready(파랑)→Vault
      Linked(초록)→Used Elsewhere(보라)→Archived(브론즈). 행 칩(설정 시만) +
      디테일 Status 타일 틴트로 잘 보이게.

### 2026-06-14 v0.4 업그레이드 — Plaud Web 패리티 · 안전한 자동분류 · 태그 사이드바
- [x] **리스트 행 Plaud Web 패리티** — 생성 일시(시각 포함, full timestamp 툴팁),
      초 단위 길이(`1h 28m 48s`), **Generated 배지**(Plaud AI 노트 존재 시 초록 체크),
      폴더 칩 + 읽음/별 점 + 태그까지 한 행에.
- [x] **안전한 자동분류** — ✨ 버튼이 바로 적용하지 않고 **미리보기 시트**
      (`classify --json` dry-run → 신뢰도순, 체크박스, 신뢰도 0.5↑ 기본 선택,
      낮은 매칭 제외). 적용은 선택분만 (`classify --apply --only`). 적용 후
      **되돌리기 배너**(`classify-undo` — 매니페스트 기반으로 정확히 Unfiled 복원).
      ⌘K 팔레트에도 Undo. config `classify_model`로 사용할 모델/구독·API 선택.
- [x] **색상 차분화 + 읽음/별** — 선택 행 핑크 채움 → 액센트 바, 마크다운 제목
      중립색. 점 의미: 초록=안 본 것, 회색=본 것, 골드 별=즐겨찾기.
      파일 table에 `seen_at`/`starred` (local-only, 클라우드 sync에도 보존).
- [x] **태그 사이드바** — 좌측에 Tags 섹션(태그별 카운트, 빈도순). 클릭 시 해당
      태그로 리스트 필터. **태그 핀**(우클릭 고정 → 상단 고정, config `pinned_tags`).
      MetadataBar 태그 첨부 폴리시(Enter 커밋, chip x 제거, 자동완성).
      CLI `tags-all` / `tag-pin`.
- [x] **버전·빌드 표시** — 패키지 스크립트가 `pyproject` 버전 + git 커밋 수(build)
      + short SHA를 Info.plist에 주입. Settings 푸터·사이드바 하단에 표시.
- [x] **기본 창 비율** — 1920×1180 (사이드바·리스트·디테일·Work Sidebar 균형).

### 2026-06-12 v0.3 업그레이드 — 파생 진행률 + P0 UX (branch improve/v0.3-ux)
- [x] **`plaud status` 재정의** — 정적 `files.status`(대부분 'new') 대신
      아티팩트에서 파생: `new`(메타만) → `cached`(detail 캐시) →
      `transcribed`(CMDS 전사) → `integrated`(통합 결과 on disk).
      `core/progress.py` SSOT, CLI `plaud status [--json] [--stage S] [--limit N]`.
      실데이터 검증: 1182개 = new 142 / cached 1025 / transcribed 7 / integrated 8.
      agent 자동 루프의 선행 조건 해소.
- [x] **Progress 타일** — 디테일 Metadata bar의 Cache 타일을 파생 단계 표시로
      교체 (Integrated/Transcribed/Cached/New, 아이콘+색상, 선택 파일만 계산).
- [x] **키워드 chip 클릭화** — 디테일 헤더 키워드 → 캡슐 버튼, 클릭 시 검색 필터.
- [x] **슬롯 결과 확대 sheet** — 슬롯 카드에 expand 버튼 → 720×560 sheet에서
      동일 렌더링 + Copy, Integrated 모드는 All/Transcript/Summary picker 공유.
- [x] **Sidebar drag-and-drop** — 파일 행 드래그 → 폴더/Unfiled 드롭
      (단일-폴더 교체 의미론, 라디오 메뉴와 같은 쓰기 경로, 타겟 하이라이트).
- [x] **시간 포맷 통일** — CMDS transcript/sections의 수기 HH:MM:SS를
      `formatMinSec`(M:SS, ≥1h H:MM:SS)으로 일원화.

### 2026-06-11 v0.2.0 업그레이드 — 폴더 단일화 · Grok CLI · 스피커/제목 편집 · 성능
- [x] **폴더 단일화** — Plaud 웹은 파일당 폴더 1개만 지원 (복수 지정 시 웹 UI 깨짐).
      `client.set_file_folders`가 2개 이상이면 ValueError, `plaud move <id> [folder]`는
      단일 폴더만 받고 기존 연결을 대체. 앱 폴더 메뉴는 체크박스 → **라디오**
      (현재 폴더 재클릭/Unfiled 선택 = 해제). `plaud folder-doctor [--apply]`로
      기존 다중-폴더 파일 진단·복구 (2026-06-11 실데이터 4건 복구 완료).
- [x] **Grok CLI 백엔드** — xAI 공식 Grok Build CLI (`~/.grok/bin/grok`) 연동.
      `grok -p <prompt>` 단일턴 호출, 프롬프트는 argv (stdin 미지원, 700KB 가드).
      서브프로세스 env에서 `XAI_API_KEY`를 제거해 **SuperGrok 구독 OAuth**로
      인증 — API 비용 없음. `data/config.json` grok backend = cli 기본.
- [x] **Plaud 서버 전사본 스피커 변경** — `plaud plaud-relabel <id> OLD=NEW …`
      (web parity: `PATCH /file/{id}` body `trans_result` + `support_mul_summ`,
      `original_speaker`는 최초 1회만 백필·보존). 앱 Plaud 탭 person.2 버튼 →
      스피커 일괄 rename 시트. 보이스프린트 roster 변경은 기존
      `speaker-rename-server` 그대로.
- [x] **제목 인라인 편집** — 디테일 헤더 제목 클릭(또는 hover 연필) → TextField,
      Enter 커밋 = 낙관적 SQLite 기록 + 백그라운드 `plaud rename`.
- [x] **Summary 슬롯 UI 정리** — 모드 세그먼트에 아이콘+색상 (Summary=파랑,
      Integrated=초록) + 모드 설명 캡션, 템플릿을 칩으로 노출.
- [x] **볼트 기반 템플릿 3종 추가** — `cmds-meeting` / `cmds-lecture` /
      `cmds-coaching`. CMDS Guide v2.7 frontmatter 규칙(따옴표 위키링크,
      영어 description), ~함체, `>[!info]` 콜아웃, Discussion/Next Steps 구조로
      볼트에 바로 저장 가능한 .md를 출력.
- [x] **성능** — `file_folders(folder_id)` 인덱스 추가, 사이드바 폴더 카운트
      N+1 → grouped JOIN 1쿼리, 카테고리 카운트 3쿼리 → 1쿼리(NOT EXISTS),
      DB 워처 알림 300ms 디바운스, masterFiles 폴더 서브쿼리 → grouped JOIN
      (실DB로 신·구 결과 동치 검증).

### 2026-06-11 업그레이드 — Plaud Web Login 인증
- [x] 앱 툴바 Auth 버튼 → **"Authenticate with Plaud"** 시트
      (`PlaudAuthSheet.swift`). Browser login (Open Plaud → Import Copied cURL)이
      기본 경로, embedded Web Login (WKWebView 캡쳐)은 fallback —
      WKWebView 안의 Google 로그인이 passkey/Bluetooth 오류를 낼 수 있어
      browser import를 기본으로 승격 (`1dba731`). 최후 수단은
      `pbpaste | uv run plaud onboard`.
- [x] CLI `plaud refresh-auth` — macOS 클립보드의 Plaud cURL을 파싱해 `.env` 갱신
      (`--stdin` 지원, `PLAUD_ENV_FILE` 존중).
- [x] CLI `plaud web-auth --stdin` — WKWebView 캡쳐 JSON을 받는 앱 내부 브리지.
      **validate-before-write**: live API 검증을 통과해야 `.env`에 쓴다.
      실제 거부(401/403)·이미 만료된 토큰이면 `.env`를 건드리지 않고
      `live_auth_failed`, 네트워크 불통이면 저장 후 `live_check_unavailable`
      (tri-state — 거부 vs 불통 구분). JSON 모드는 항상 exit 0, 호출자는
      `status` 필드로 판정.
- [x] CLI `plaud auth` — JWT exp 기반 오프라인 만료 카운트다운, `--live`로
      실제 토큰 검증.
- [x] 보안 계약: `.env`는 0600 권한으로 기록, 기존 `.env.bak-<epoch>` 백업은
      완전 제거 (디스크에 자격증명 사본을 남기지 않음). WKWebView 캡쳐 핸들러는
      `*.plaud.ai` origin으로 제한.

### Progressive disclosure + vault graph
- [x] `core/disclosure.py` 도입 — 4단계 progressive-disclosure 쿼리 API
      (L0 `peek` → L1 `brief` → L2 `outline` → L3 `deep`, 각 층이 이전 층의 superset).
      CLI `peek` / `brief` / `outline-of` / `deep` / `query`가 공유. 자세한 계약은
      `docs/DISCLOSURE.md` 참고.
- [x] `core/locator.py` 도입 — 로컬 Plaud 데이터의 canonical resource locator.
      `plaud://{kind}/{file_id}` 형태 stable URI로 외부 파이프라인(embedding/RAG/
      Obsidian sync)이 내부 디렉터리 구조를 몰라도 enumerate/read 가능. CLI
      `resources` / `show`로 노출.
- [x] `core/vault_index.py` 도입 — Obsidian vault `.md`를 incremental(mtime) 스캔해
      frontmatter(aliases/tags/type)를 인덱싱, Plaud 키워드를 실제 노트로 resolve.
      CLI `vault-index`(인덱스 빌드) / `vault-link`(노트 연결)로 노출. 저장 스키마는
      `docs/STORAGE.md` 참고.

### 2026-05-11 업그레이드
- [x] `core/classification.py` SSOT 도입 — Obsidian 볼트 분류 체계 문맥 기반
      14개 카테고리 taxonomy. `metadata-generate`가
      `folder_name` · `category` · `usage_status`를 동시 갱신하고 Plaud 폴더로 이동.
- [x] 앱 사이드바에 **Work** 섹션 추가 — taxonomy 카테고리별 카운트와 빠른 필터.
      `core/storage.py`에 카테고리 group-by 쿼리 + Swift `Database` view model 확장.
- [x] CLI `folder-plan`, `classify --apply` 추가 (taxonomy dry-run / 일괄 적용).
- [x] `core/model_registry.py` 도입 — Obsidian 볼트
      `40. Docs/49. API Information` frontmatter에서 Claude/Codex/Gemini/Grok SOTA
      모델 preset을 로드해 CLI `plaud models`와 앱 AI Inspector 슬롯이 공유.
- [x] Settings 시트 레이아웃 재구성 + 사이드바 토글 동작 수정. 툴바 아이콘 사이즈
      통일 (`ee51c36`).
- [x] Metadata bar의 `usage_status`가 심볼 + 라벨 picker로 정리됨
      (`unused`/`metadata-ready`/`vault-linked`/`used-elsewhere`/`archived`).
- [x] 앱 UI 컨트롤 폴리시 — Detail 헤더, AI Inspector 슬롯 카드, tag chip 간격
      정리 (`2e522b5`).
- [x] Plaud 네트워크 실패 처리 정제 — `core/client.py`에서 메시지 표준화,
      Swift `FileStore`가 traceback 대신 사용자용 alert로 표면화. 회귀 테스트
      추가 (`tests/test_client.py`).

### 2026-04-30 업그레이드
- [x] `cmds-integrate` 중복 CLI 정의 제거 — 단일 구현이 `core.integrate`
      파이프라인을 호출.
- [x] 기록 선택 시 좁은 창에서 디테일/AI 패널이 사이드바와 목록을 밀어내던
      SwiftUI 레이아웃 문제 수정 — AI Inspector는 폭이 부족하면 toolbar sheet로 표시.
- [x] `/Applications`에서 실행한 패키징 앱이 GUI PATH 차이로 `uv`를 못 찾던 문제 수정.
      Swift 앱의 `/usr/bin/env uv` fallback을 제거하고 절대 `uv` 후보 경로만 사용.
- [x] 이전 실행의 modal alert/window state가 되살아나는 것을 막기 위해
      macOS state restoration 저장/복원 비활성화.
- [x] Integrated output 파서가 새 delimiter
      (`===FINAL_TRANSCRIPT_BEGIN===` / `===SUMMARY_BEGIN===`)와 기존
      `===TRANSCRIPT===` legacy template을 모두 지원.
- [x] delimiter 누락 시 raw model output을 summary에 보존하고 transcript에는
      `(no transcript section)`을 명시해 조용한 데이터 유실 방지.
- [x] `pytest` / `ruff` dev dependency 추가 및 최소 회귀 테스트 5개 추가.
- [x] Swift 앱에서 CLI 실패 exit code + output을 alert로 표시.
- [x] Plaud immutable `file_id` 기준 로컬 note metadata 레이어 추가:
      `note_metadata`, `note_tags`, `note_references`.
- [x] Obsidian-style tag normalization 추가 — `#` 제거, 공백은 hyphen 처리,
      frontmatter용 plain tag 보존.
- [x] CLI 추가: `metadata`, `tags`, `tag-add`, `tag-remove`,
      `metadata-generate`, `meeting-note`.
- [x] 앱 디테일 헤더에 tag chips, 수동 tag 입력, auto metadata 생성,
      CMDS 회의록 작성 버튼 추가.
- [x] Obsidian 볼트 system files/meeting template/Claude Code skills를 참고하는
      `metadata.md`, `vault-meeting-note.md` 템플릿 추가.
- [x] Obsidian 볼트 분류 체계 기반 녹음 taxonomy 추가:
      `10. Meetings`, `11. AI 강의`, `12. 지식관리`, `13. Consulting & AX`,
      `14. Product & Engineering`, `15. Partnerships & Pipeline`,
      `21. Personal & Family`, `22. Spirituality`, `23. Health & Biohacking`,
      `24. Contracts & Finance`, `30. Jazz & Music`, `32. Media & Interviews`.
      (generic 기본값 — `data/classification.json`으로 사용자 오버라이드 가능)
- [x] `metadata-generate` 실행 시 Plaud immutable `file_id` 기준으로
      `folder_name`, `category`, `usage_status`를 저장하고 해당 Plaud 폴더로 이동.
- [x] 앱 Metadata bar에 folder/usage status 표시와 usage status 메뉴 추가.

### Plaud 통합
- [x] cURL 기반 인증 (`.env`에 4개 헤더, `plaud onboard`로 자동 추출)
- [x] file list 동기화 (limit 2000, ~1000개 풀로딩)
- [x] folder CRUD (create/rename/delete, 7색 팔레트 + iconfont→SF Symbol 매핑)
- [x] file → folder 이동 (`PATCH /file/{id}` body `{filetag_id_list}`)
- [x] 전사/요약/outline content_list S3 자동 dereference
- [x] 다중 summary 변형 (auto_sum_note + sum_multi_note × N) 모두 캡처
- [x] AVPlayer 오디오 스트리밍 (signed temp_url, 다운로드 없음)
- [x] 다운로드 (audio export)
- [x] 휴지통(trash) 동기화
- [x] 30초 폴링 + DB watcher (.db / .db-wal / .db-shm mtime+size)
- [x] 디테일 백그라운드 lazy fetch + 캐시
- [x] Backfill 버튼: 1024개 파일 전사/요약 일괄 캐시 (parallel=6)

### CMDS (ElevenLabs Scribe)
- [x] 임시 mp3 다운로드 → 업로드 → 화자분리 전사 → 임시파일 삭제
- [x] Auto / 1-10명 화자 수 옵션 (`num_speakers`)
- [x] word-level 결과를 화자/공백 기준 segment로 그룹화
- [x] 침묵 기반 conversation section 자동 분할 (3-60초 조정 가능)
- [x] Section별 별도 화자 라벨 매핑 sheet
- [x] Saved speakers DB (self 마크 + 드롭다운에 ★ 표시)
- [x] CLI: `cmds-transcribe` / `cmds-relabel --start --end` / `cmds-integrate`

### AI Summary (우측 패널)
- [x] 슬롯 시스템 (name + provider + model_id + template, slots.json)
- [x] Summary / Integrated 두 모드 picker
- [x] **Integrated 파이프라인**: Plaud 전사 + 요약 + CMDS 전사를 한 번에 모델에 던져
      strict marker 또는 legacy `===TRANSCRIPT===` 마커로 통합 요약 +
      정리된 최종 transcript 두 결과물 분리 저장
- [x] 슬롯 카드: Generate / Re-generate / Show / Hide / Copy / Delete
- [x] Integrated 모드 view picker: All / Transcript / Summary
- [x] Copy 메뉴: Summary 모드 단순 / Integrated 모드 3단 분리 복사
- [x] 슬롯 추가 sheet (provider · SOTA preset/custom model id · template)
- [x] 폴더 reveal 버튼 (`data/integrated/{file_id}` Finder 열기)

### 모델 백엔드
- [x] CLI 모드: `claude --print` / `codex exec` / `gemini --prompt-interactive=false`
      (각 CLI의 OAuth/구독 자동 활용)
- [x] API 모드: 직접 HTTP
      - Anthropic: `/v1/messages` + `ANTHROPIC_API_KEY`
      - OpenAI: `/v1/chat/completions` + `OPENAI_API_KEY`
      - Gemini: `generativelanguage.googleapis.com/.../generateContent` + `GEMINI_API_KEY`
      - xAI/Grok: `api.x.ai/v1/chat/completions` + `XAI_API_KEY`
- [x] 모델별 backend 개별 선택 (config-backend claude cli)
- [x] API 모드 model id 핀 가능 (claude-opus-4-7 등)
- [x] CMDS API Information 기반 SOTA 모델 프리셋 목록 (`plaud models`) +
      AI Summary 슬롯별 custom model id 선택
- [x] `~/.zshrc` API 키 fallback 파싱

### Settings 시트 (툴바 gear)
- [x] 모델별 cli / api segmented picker
- [x] API model id 인풋
- [x] Output path override (transcripts / summaries / integrated) + folder picker
- [x] env var hint 표시 (api 모드일 때)

### Templates
- [x] frontmatter 기반 (name, description)
- [x] Placeholder: `{transcript}` `{title}` `{keywords}` `{speakers}`
      `{cmds_transcript}` `{plaud_transcript}` `{plaud_summaries}`
- [x] 기본 4개 제공: default · meeting · lecture · integrated
- [x] CLI: list / show / save / delete
- [x] Finder에서 templates 폴더 열기 버튼

### Obsidian 송출
- [x] `plaud obsidian <id>` — transcript + 모든 summary 변형 묶어 Claude Code 프롬프트 생성
- [x] AppleScript로 새 Terminal에서 `claude < prompt.txt` 자동 실행
- [x] CMDS-vault 경로 자동 주입 + 옵시디언-스킬 활용

### CLI (총 ~70개 명령)
```
peek / brief / outline-of / deep / query / resources / show / vault-index / vault-link /
list / sync / sync-content / contents / detail / transcript / summary / outline /
download / status / dashboard / metadata / usage-status / tags / tag-add / tag-remove /
metadata-generate / meeting-note / note-edit / move / rename /
folders / folder-create / folder-rename / folder-delete /
cmds-transcribe / cmds-relabel / cmds-summarize / cmds-integrate /
templates / template-show / template-save / template-delete / models / folder-plan / classify / folder-doctor /
slots / slot-add / slot-delete /
speakers / speaker-add / speaker-delete / server-speakers / speaker-rename-server / plaud-relabel /
config / config-vault / config-author / config-backend / config-model / config-path / paths /
audio-url / export / obsidian / web / onboard / auth / refresh-auth / web-auth
```

---

## 3. 알려진 제한

- **Plaud SPA 임베드 제한 (앱 UI)**: web.plaud.ai의 SPA가 js-cookie 기반 인증이라
  fetch 헤더 인젝션만으로는 앱 UI 임베드 불가 — 앱 UI는 native 유지. 단,
  **로그인 페이지 임베드는 자격증명 캡쳐 용도로는 동작**한다 (Auth 시트의
  embedded Web Login fallback). WKWebView 안의 Google 로그인이 passkey/Bluetooth
  오류를 낼 수 있어 browser cURL import가 기본 경로.
- **CLI 인증은 각 CLI 책임**: claude/codex/gemini를 셸에서 미리 로그인해야
  CLI 모드 사용 가능. 앱이 토큰을 다루지 않음 (의도적).
- **Gemini CLI 미설치 환경**: 현재 시스템에 `gemini` 미설치 → API 모드로
  전환하거나 `npm install -g @google/gemini-cli`.
- **WKWebView SwiftPM 한계**: SwiftUI `VideoPlayer`가 unbundled executable에서
  demangling 크래시. AVKit `AVPlayerView`를 NSViewRepresentable로 감싸 우회.
- **Web에서 변경한 file→folder 매핑**: 사이드바 카운트는 30초 안에 반영되지만
  완전한 매핑 동기화는 detail fetch (Backfill / 파일 클릭) 후에야 적용.
- **ElevenLabs 비용**: 9분 ≈ 5,081 chars 소진. Creator $22 plan = 약 9시간 STT.
  TTS와 quota 공유.
- **화자 식별 ≠ 변별**: STT는 음향 기반 클러스터링만 가능 — "이 목소리=특정 화자"는
  사후 라벨링으로 해야 함. Section-aware relabel UI로 해결.

---

## 4. 우선순위 To-do

### P0 (UX 다듬기)
(2026-06-12 v0.3에서 전부 완료 — §2 참고)

### P1 (기능 확장)
- [ ] **Audio playback synced with transcript** — 현재 시간 위치 highlight,
      transcript 클릭 → 해당 지점으로 seek
- [ ] **Speaker identification heuristic**: 첫 30초의 발화 빈도/길이 패턴으로
      "self일 가능성 높음" 자동 추정 + 1-click 확인
- [ ] **Topic-shift 자동 감지**: 침묵 기반 분할 외에 LLM에 transcript 던져
      "주제 전환 지점 timestamp 추출" 모드 (옵션)
- [ ] **배치 transcribe**: 폴더 단위 또는 검색 결과 단위로 ElevenLabs Scribe
      일괄 실행 (parallel=N)
- [ ] **Saved searches**: 자주 쓰는 필터(특정 폴더 + 키워드 + 미캐시)를 사이드바에
      저장
- [ ] **Slot 결과 비교 뷰**: 같은 파일에서 Claude vs Codex vs Gemini 결과를
      side-by-side 표시
- [ ] **Whisper 백엔드 옵션**: ElevenLabs 외 OpenAI Whisper API 추가
      (시간당 $0.36, 화자분리는 pyannote 별도)
- [ ] **Mind map export** (Plaud 웹에 있는 기능): file detail에서 추가 데이터타입
      찾아 import

### P2 (자동화)
- [ ] **Agent 자율 루프**: cron 또는 launchd로 매시간 sync → 새 파일 detail 페치 →
      자동 transcribe → 자동 integrated summary → 자동 Obsidian
- [ ] **Hook into Obsidian on save**: 통합 요약 생성 즉시 옵시디언 vault에
      .md 파일 자동 생성 (현재는 `plaud obsidian` 수동)
- [ ] **Webhook-style notification**: 새 녹음 도착 시 macOS 알림
- [ ] **Apple Silicon용 .app 번들**: 현재 SwiftPM debug binary →
      [SwiftBundler](https://github.com/stackotter/swift-bundler)로 Info.plist
      포함 .app 패키징 (그래야 SwiftUI VideoPlayer 정상 사용 가능)

### P3 (장기)
- [ ] **Voice fingerprinting**: 자주 만나는 화자별 voiceprint 등록 → Scribe
      결과의 speaker_X를 자동 매핑 (서드파티 라이브러리 필요)
- [ ] **Multi-vault support**: 회사용/개인용 옵시디언 vault 분기
- [ ] **iOS companion app**: 같은 Plaud 데이터에 폰에서 접근
      (SwiftData 동기화 필요)
- [ ] **Local LLM 옵션**: Ollama로 통합 요약 (privacy 민감 케이스)

---

## 5. 검증된 워크플로우

```
1. 앱 Auth 버튼 → "Authenticate with Plaud"   (최초 1회 + 토큰 만료 시.
   CLI는 cURL 복사 후 plaud refresh-auth — 클립보드 자동.
   fallback: pbpaste | plaud onboard. 상태 확인: plaud auth)
2. plaud sync             (1024 파일 메타데이터 캐시)
3. (선택) plaud sync-content   (전사/요약 일괄 백필, 8-10분)
4. 앱 실행 → 파일 클릭     (캐시 없으면 자동 detail 페치)
5. CMDS 탭 → Transcribe   (ElevenLabs 화자분리)
6. Section relabel        (speaker_0=Speaker A 등)
7. AI Inspector 슬롯 → Generate (Integrated 모드)
8. 결과 확인 → Send to Obsidian or Copy
```

---

## 6. 주요 결정 기록

- **SwiftUI executable** vs Xcode app: 빠른 iteration 우선 → SwiftPM debug
  binary. `.app` 번들은 P2에서 처리.
- **GRDB** vs sqlite3 직접: read/write 풀 + StatementArguments + FetchableRecord로
  타입 세이프. 의존성 1개로 가치 충분.
- **Optimistic write 패턴**: 사용자 액션 → Swift가 즉시 SQLite 쓰고 reload →
  Python CLI는 백그라운드. 사용자가 네트워크 대기를 안 함.
- **Markdown 결과물 디스크 저장**: SQLite blob에 안 넣음. CLI/Obsidian/git에서
  직접 접근 가능 + diff/grep 자유.
- **CLI 모드 우선**: 사용자가 claude/codex 구독 보유, OAuth 활용 시 사실상 무료.
  API는 fallback.
- **Web embed 시도 실패 후 native 회귀**: 1시간 가량 try했지만 SPA의 cookie
  기반 인증이 fetch 인젝션으로 우회 안 됨. native가 폴더 edit/delete + 모든
  Plaud 기능 재구현해야 했지만 결국 더 빠른 UX + 양방향 sync 자동.
  (2026-06-11 부분 번복: 앱 UI 임베드는 여전히 기각이지만, **로그인 자격증명
  캡쳐용 WKWebView**는 Auth 시트의 fallback으로 부활 — 기본은 browser cURL
  import. §3 참고.)
- **인증 보안 계약 (2026-06-11)**: `.env`는 0600으로 기록하고
  `.env.bak-<epoch>` 온디스크 백업은 제거 — 디스크에 자격증명 사본을 남기지
  않는다. `web-auth`는 live 검증을 통과해야 `.env`를 쓴다
  (validate-before-write); 네트워크 불통이면 저장 후 `live_check_unavailable`
  경고로만 알린다.

---

## 7. 환경

- **macOS**: 14+ (Sonoma)
- **Python**: 3.11+ (`uv` 권장)
- **Swift**: 5.9+
- **CLIs (옵션)**: `claude` (Anthropic), `codex` (OpenAI), `gemini` (Google)
- **API keys (옵션)**: `ANTHROPIC_API_KEY` / `OPENAI_API_KEY` / `GEMINI_API_KEY` /
  `XAI_API_KEY` / `ELEVENLABS_API_KEY` (필수, ~/.zshrc fallback OK)
- **Obsidian Vault**: `<your-obsidian-vault>` (선택)
  (env: `PLAUD_OBSIDIAN_VAULT`로 지정)
