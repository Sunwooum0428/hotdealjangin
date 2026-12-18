# 핫딜장인 (첫 버전)

어제보다 가격이 내려간 쿠팡 상품(쿠팡 파트너스 API)과 커뮤니티 핫딜을 한곳에 모아 보여주는 웹앱이에요.
설치할 프로그램 없이 윈도우 기본 PowerShell만으로 돌아가요.

## 실행
1. `start.cmd`를 더블클릭해요.
2. 브라우저에서 http://localhost:8787 이 열려요. 끌 때는 검은 창을 닫으면 돼요.

## 쿠팡 "어제보다 3% 이상 내려간 상품"
- 쿠팡 파트너스 API로 골드박스와 카테고리별 베스트 상품(`config.json`의 `coupang.categories`, 카테고리당 100개)의 가격을 1시간마다 기록해요.
- 한국 날짜 기준으로 **어제 마지막 가격보다 오늘 가격이 `priceDrop.minPercent`(기본 3%) 이상 싸면** 첫 화면의 "📉 어제보다 3%↓" 탭에 떠요.
- 기록이 7일 이상 쌓이면, 지금까지 기록 중 가장 싼 가격일 때 "기록 중 최저가" 표시가 붙어요.
- 가격 기록이 하루 이상 쌓여야 비교를 시작해요. API 키를 넣은 다음 날부터 결과가 나와요.
- **API 키 없이 화면만 보려면** `powershell -ExecutionPolicy Bypass -File server.ps1 -Demo`로 실행해요. 가짜 상품에 "예시 데이터" 표시가 붙어요. 공개 사이트에는 쓰지 마세요.

## 유튜브 인기 쇼핑 쇼츠 TOP 20
- YouTube Data API(공식, 무료)로 최근 7일 동안 올라온 쇼핑 쇼츠를 `config.json`의 `youtube.queries` 키워드로 찾아요. 조회수 순으로 20개를 보여줘요.
- 6시간마다 갱신하고, 하루 사용량은 약 2,000 유닛으로 무료 한도(10,000) 안이에요.
- **API 키 받기:** Google Cloud Console에서 프로젝트를 만들고 "YouTube Data API v3"를 사용 설정해요. 사용자 인증 정보에서 API 키를 만들고, `config.json`의 `youtube.apiKey`에 넣거나 GitHub Secrets에 `YOUTUBE_API_KEY`로 넣어요.
- 틱톡은 국내 인기 상품을 가져올 공식 API가 없어서 넣지 않았어요.

## 유튜브 차트 (지금 바이럴, 천만뷰)
- 같은 유튜브 API 키를 써요. 3시간마다 한국 인기 급상승 50개를 받아 **시간당 조회수** 순으로 다시 줄 세워요.
- 천만뷰는 최근 `youtube.bigDays`(기본 30)일 안에 올라와 `youtube.bigMinViews`(기본 1000만)회를 넘긴 영상이에요. 하루 약 800 유닛을 더 써요.

## 쿠팡·11번가 가격비교
- 11번가 Open API 상품검색(공식, 무료)으로 쿠팡 상품과 같은 상품의 11번가 판매처 가격을 찾아 비교해요. 2시간마다 최대 `naver.maxProducts`(기본 40)개, 그리고 `naver.keywords`의 인기 상품을 비교해요. (설정 이름은 예전 그대로 `naver.*`를 써요.)
- **키 받기:** openapi.11st.co.kr → 11번가 셀러오피스 계정으로 로그인 → API 관리 → 서비스 등록에서 키를 받아 GitHub Secrets에 `ELEVENST_API_KEY`로 넣어요. **키는 180일마다 만료**되니 반년마다 새로 받아 바꿔 넣어요.
- 네이버 쇼핑 검색 API는 2026-07-31 신규 발급이 끝나 새로 받을 수 없어요. 예전 키(`NAVER_CLIENT_ID`, `NAVER_CLIENT_SECRET`)가 있고 11번가 키가 없을 때만 네이버로 비교해요.
- 네이버·에누리는 가격을 가져오지 않고, 상품마다 검색 결과로 가는 바로가기 링크만 달아요.
- 상품명 단어가 절반 이상 겹치고 가격이 비슷한 결과만 같은 상품으로 봐요. 그래도 옵션, 묶음 수가 다른 상품이 섞일 수 있어서 화면에 "배송비, 카드 할인 제외"와 출처를 표시해요.

## GitHub Pages에 올리기 (PC가 꺼져 있어도 휴대폰에서 보기)
1. github.com에 로그인하고 오른쪽 위 **+ → New repository**를 눌러요.
   - 이름: `hotdealjangin`
   - **Public**으로 만들어요. 무료 Pages는 공개 저장소에서만 돼요.
2. 새 저장소 화면에서 **uploading an existing file**을 누르고, 이 폴더 안의 파일과 폴더를 **`data` 폴더만 빼고** 모두 끌어다 놓은 뒤 **Commit changes**를 눌러요.
   - `.github` 폴더가 꼭 같이 올라가야 해요.
   - 안 올라갔다면 **Add file → Create new file**을 눌러요. 이름 칸에 `.github/workflows/collect.yml`을 적고, 이 폴더의 같은 파일 내용을 붙여넣으면 돼요.
3. 저장소에서 **Settings → Pages**로 가서 **Source를 "GitHub Actions"**로 바꿔요.
4. **Actions** 탭 → **핫딜 수집 및 배포** → **Run workflow**를 눌러요. 1~2분 뒤 초록 체크가 뜨면 성공이에요.
5. 도메인 연결 전에는 `https://<내아이디>.github.io/hotdealjangin/`, 연결 후에는 `https://hotdealjangin.com/` 주소를 휴대폰에서 열고, **홈 화면에 추가**를 누르면 앱처럼 쓸 수 있어요.

이후로는 10분마다 자동으로 새 핫딜을 모아요. GitHub 사정에 따라 몇 분씩 늦어질 수 있어요.

**비밀키 넣기:** 쿠팡 키와 텔레그램 토큰은 `config.json`에 쓰지 마세요. 공개 저장소라 누구나 볼 수 있어요. 대신 **Settings → Secrets and variables → Actions**에 넣어요.
- **Secrets**: `COUPANG_ACCESS_KEY`, `COUPANG_SECRET_KEY`, `COUPANG_SUB_ID`, `TELEGRAM_BOT_TOKEN`, `TELEGRAM_CHAT_ID`, `YOUTUBE_API_KEY`, `ELEVENST_API_KEY`, (예전 키가 있을 때만) `NAVER_CLIENT_ID`, `NAVER_CLIENT_SECRET`
- **Variables**: `ALERT_KEYWORDS`에 키워드를 쉼표로 구분해서 넣어요 (예: `에어팟,닌텐도,다이슨`)

**주의:** 공개 저장소는 60일 동안 아무 변경이 없으면 GitHub가 예약 실행을 멈춰요. 멈췄다는 메일이 오면 Actions 탭에서 다시 켜면 돼요.

## 도메인 연결 (hotdealjangin.com)
1. 가비아, 후이즈, Cloudflare 중 한 곳에서 `hotdealjangin.com`을 사요.
2. 도메인 회사의 **DNS 관리** 화면에서 아래 레코드를 추가해요. 원래 있던 같은 이름의 A 레코드는 지워요.
   | 종류 | 이름(호스트) | 값 |
   |---|---|---|
   | A | @ | 185.199.108.153 |
   | A | @ | 185.199.109.153 |
   | A | @ | 185.199.110.153 |
   | A | @ | 185.199.111.153 |
   | CNAME | www | `<내아이디>.github.io` |
3. GitHub 저장소 **Settings → Pages → Custom domain**에 `hotdealjangin.com`을 적고 **Save**를 눌러요.
4. DNS가 퍼지는 데 몇 분~하루가 걸려요. 초록 체크가 뜨면 **Enforce HTTPS**를 켜요.
- `public/CNAME`, `sitemap.xml`, `robots.txt`, 페이지의 대표 주소는 이미 `hotdealjangin.com`으로 맞춰 뒀어요.

## 검색 등록 (네이버, 구글)
1. **네이버 서치어드바이저**(searchadvisor.naver.com) → 웹마스터 도구 → `https://hotdealjangin.com` 등록 → 소유 확인에서 **HTML 태그**를 고르고, 받은 `content` 값을 `public/index.html`의 `naver-site-verification`에 넣어 올려요.
2. 확인되면 **요청 → 사이트맵 제출**에 `https://hotdealjangin.com/sitemap.xml`, **웹 페이지 수집**에 첫 페이지 주소를 넣어요.
3. **구글 서치콘솔**도 같은 방법으로 `google-site-verification`에 넣고 사이트맵을 제출해요.
4. 반영까지 며칠~몇 주 걸려요. "핫딜장인"은 금방 잡히고, "가격비교사이트" 같은 큰 검색어는 오래 걸려요.
## 모으는 곳
| 소스 | 방식 | 주기 |
|---|---|---|
| 뽐뿌, 해외뽐뿌 | 공식 RSS | 5분, 10분 |
| ↳ 집 컴퓨터가 켜져 있을 때 | `rss-send.ps1`이 10분마다 RSS를 받아 `rss` 브랜치로 보냄 | 10분 |
| 루리웹 유저 핫딜 | 공식 RSS | 5분 |
| 딜바다 국내 핫딜 | 목록 페이지 (제목·가격·분류·링크만, 뽐뿌·루리웹과 겹치면 하나만) | 10분 |
| 쿠팡 골드박스 | 쿠팡 파트너스 공식 API | 60분 |

**뺀 곳:** 펨코(robots.txt가 일반 수집기를 막음), 퀘이사존과 아카라이브(자동 접속 차단), 네이버 카페(로그인 필요).
차단을 우회하지 않는 게 원칙이에요.

수집 주기는 `config.json`의 `intervalMinutes`로 바꿀 수 있어요. 사이트에 부담을 주지 않도록 코드에 최소 간격(3~30분)이 걸려 있어요.

## 쿠팡 파트너스 연결
1. 쿠팡 파트너스 → 추가기능 → Open API에서 Access Key와 Secret Key를 발급받아요. (최종 승인을 받은 계정만 발급돼요.)
2. `config.json`의 `coupang.accessKey`, `coupang.secretKey`에 넣고 다시 실행해요.
3. `subId`에 채널 이름을 넣으면 쿠팡 리포트에서 어디서 팔렸는지 구분할 수 있어요.

## 휴대폰 알림 (텔레그램)
1. 텔레그램에서 `@BotFather`에게 `/newbot`을 보내 봇을 만들고 토큰을 받아요.
2. 만든 봇에게 아무 메시지나 보낸 뒤, 브라우저에서 `https://api.telegram.org/bot<토큰>/getUpdates`를 열어 `chat.id` 숫자를 확인해요.
3. `config.json`의 `telegram.botToken`, `telegram.chatId`, `alertKeywords`를 채우고 다시 실행해요.

웹 화면의 키워드 알림은 브라우저에 저장되고, 페이지를 열어둔 동안 작동해요.

## 지켜야 할 것
- 커뮤니티 글은 **제목, 가격, 원문 링크만** 보여줘요. 본문과 이미지를 복사해서 게시하지 마세요.
- 커뮤니티 글의 쇼핑 링크를 내 제휴 링크로 바꾸지 마세요.
- 공개 서비스로 키우기 전에는 각 커뮤니티 운영진에게 허락을 받는 게 안전해요.
- 쿠팡 상품에는 파트너스 문구를 꼭 표시해요. 화면 하단에 이미 들어가 있어요.

## 파일 구성
- `server.ps1`: 수집기, 저장, 텔레그램 알림, 웹 서버
- `public/index.html`: 화면
- `config.json`: 설정
- `data/deals.json`: 모은 핫딜 (최근 600건)
