package sharev.gathering.adapter.outbound.jpa.repository

import org.springframework.data.jpa.repository.JpaRepository
import org.springframework.transaction.annotation.Transactional
import sharev.gathering.adapter.outbound.jpa.entity.IntroductionJpaEntity
import java.util.*

@Transactional(readOnly = true)
interface IntroductionRepository : JpaRepository<IntroductionJpaEntity, Long> {
    fun findByGatheringIdAndVersion(gatheringId: UUID, version: Int): IntroductionJpaEntity?
    fun findTopByGatheringIdOrderByIdDesc(gatheringId: UUID): IntroductionJpaEntity?
}
