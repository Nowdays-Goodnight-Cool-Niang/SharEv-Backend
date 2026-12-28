-- 행사 :count개를 만들고 id를 출력한다(create-gatherings.sh). 단계마다 새 행사를 쓴다(카운터를 되돌리지 않음).
-- 가입(join)은 행사 존재만 본다. 신청 기간은 넉넉히 열어 둔다.
INSERT INTO gatherings (gathering_id, visible, team_id, title, content, start_at, end_at, place,
                        register_start_at, register_end_at)
SELECT gen_random_uuid(),
       'PUBLIC',
       t.team_id,
       :'label' || '-' || n,
       'loadtest',
       NOW() + INTERVAL '1 day',
       NOW() + INTERVAL '2 days',
       'loadtest',
       NOW() - INTERVAL '1 day',
       NOW() + INTERVAL '1 day'
FROM teams t,
     generate_series(1, :count) AS n
WHERE t.title = 'loadtest'
ORDER BY n
RETURNING gathering_id;
