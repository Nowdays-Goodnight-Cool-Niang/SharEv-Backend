package sharev.gathering.adapter.outbound.jpa.repository

import org.springframework.data.jpa.repository.JpaRepository
import org.springframework.transaction.annotation.Transactional
import sharev.gathering.adapter.outbound.jpa.entity.GatheringJpaEntity
import sharev.team.adapter.outbound.jpa.entity.TeamJpaEntity
import java.util.*

@Transactional(readOnly = true)
interface GatheringRepository : JpaRepository<GatheringJpaEntity, UUID>, GatheringRepositoryCustom {
    fun findAllByTeam(team: TeamJpaEntity): List<GatheringJpaEntity>
}
