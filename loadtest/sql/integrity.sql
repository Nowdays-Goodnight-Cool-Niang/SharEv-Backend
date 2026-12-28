-- 회차 끝 정합성(integrity.sh). :'gids' = 쉼표로 이은 행사 id
--   cards               저장된 카드 수(= 가입 성공 수)
--   max_join_order      가장 큰 번호(0부터)
--   gaps                0..max 사이 빈 번호 = max + 1 - cards
--   issued              발급된 번호 수 = last_join_order + 1
--   issued_without_card 발급됐지만 카드가 없는 번호 = issued - cards (발급 뒤 저장 실패 · 순번 겹침 · range 변형이 받아 두고 못 쓴 꼬리)
--   dup_join_order      같은 순번의 카드 수 - 1의 합(UNIQUE가 막으므로 0이어야 함)
-- 같은 번호의 카드 두 장은 UNIQUE(uk_cards_gatherings_join_order)가 막으므로 표에 나오지 않는다.
SELECT g.gathering_id,
       COUNT(c.card_id)                                      AS cards,
       MAX(c.join_order)                                     AS max_join_order,
       COALESCE(MAX(c.join_order) + 1, 0) - COUNT(c.card_id) AS gaps,
       COALESCE(s.last_join_order + 1, 0)                    AS issued,
       COALESCE(s.last_join_order + 1, 0) - COUNT(c.card_id) AS issued_without_card,
       COUNT(c.join_order) - COUNT(DISTINCT c.join_order)    AS dup_join_order
FROM gatherings g
         LEFT JOIN cards c ON c.gathering_id = g.gathering_id
         LEFT JOIN join_order_sequences s ON s.gathering_id = g.gathering_id
WHERE g.gathering_id = ANY (string_to_array(:'gids', ',')::UUID[])
GROUP BY g.gathering_id, s.last_join_order
ORDER BY g.gathering_id;
