-- 409를 받은 계정 확인(integrity.sh). :'pairs' = '행사id:계정id' 를 쉼표로 이은 목록(k6 <RUN_ID>.409.log에서 뽑음)
-- 시험에서는 계정마다 행사에 한 번만 가입한다. 그래서 409인데 그 계정의 카드가 없으면 '이미 가입'이 아니라
-- 순번 겹침(uk_cards_gatherings_join_order 위반이 JOIN_ALREADY로 바뀐 것)이다.
WITH received AS (
    SELECT split_part(pair, ':', 1)::UUID   AS gathering_id,
           split_part(pair, ':', 2)::BIGINT AS account_id
    FROM unnest(string_to_array(:'pairs', ',')) AS pair
    WHERE pair <> ''
)
SELECT COUNT(*)                                       AS got_409,
       COUNT(*) FILTER (WHERE c.card_id IS NULL)      AS got_409_without_card,
       COUNT(*) FILTER (WHERE c.card_id IS NOT NULL)  AS got_409_with_card
FROM received r
         LEFT JOIN cards c ON c.gathering_id = r.gathering_id AND c.account_id = r.account_id;
