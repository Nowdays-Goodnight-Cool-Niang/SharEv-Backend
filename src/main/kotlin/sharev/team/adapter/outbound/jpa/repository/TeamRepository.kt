package sharev.team.adapter.outbound.jpa.repository

import org.springframework.data.jpa.repository.JpaRepository
import org.springframework.transaction.annotation.Transactional
import sharev.team.adapter.outbound.jpa.entity.TeamJpaEntity

@Transactional(readOnly = true)
interface TeamRepository : JpaRepository<TeamJpaEntity, Long> {

}
