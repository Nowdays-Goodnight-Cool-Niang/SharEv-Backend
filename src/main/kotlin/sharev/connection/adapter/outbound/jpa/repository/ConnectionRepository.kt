package sharev.connection.adapter.outbound.jpa.repository

import org.springframework.data.jpa.repository.JpaRepository
import org.springframework.transaction.annotation.Transactional

@Transactional(readOnly = true)
interface ConnectionRepository : JpaRepository<sharev.connection.adapter.outbound.jpa.entity.ConnectionJpaEntity, Long>
