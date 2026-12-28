-- 부하 측정 시드(init-db.sh가 ddl.sql 바로 뒤에 한 번 적용).
-- 계정 :accounts개(기본 9,000 = 행사당 번호 상한). account_id = 1..:accounts
--   handle이 있어야 ROLE_VERIFIED(가입 API 권한)다: ^[a-zA-Z0-9_]{4,20}$ · UNIQUE
--   oauth_accounts = 가짜 카카오(fake-kakao)가 돌려주는 id와 짝을 맞춘다: id = '3' || 9자리 번호(예: 1 → 3000000001)
--   그래서 OAuth 로그인이 새 계정을 만들지 않고 이 계정을 찾는다(OAuthAccountService.login).
INSERT INTO accounts (role, name, email, handle)
SELECT 'USER', 'loadtest_' || n, 'loadtest_' || n || '@loadtest.local', 'lt_' || lpad(n::text, 6, '0')
FROM generate_series(1, :accounts) AS n;

INSERT INTO oauth_accounts (provider, subject_identifier, account_id)
SELECT 'KAKAO', '3' || lpad(n::text, 9, '0'), n
FROM generate_series(1, :accounts) AS n;

-- 행사를 만들 팀(gatherings.team_id FK)
INSERT INTO teams (certification, title)
VALUES ('NONE', 'loadtest');
