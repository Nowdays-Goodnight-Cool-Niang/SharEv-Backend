package sharev.link.adapter.outbound.jpa.repository

import org.springframework.data.jpa.repository.JpaRepository
import org.springframework.transaction.annotation.Transactional
import sharev.link.adapter.outbound.jpa.entity.LinkJpaEntity

@Transactional(readOnly = true)
interface LinkRepository : JpaRepository<LinkJpaEntity, Long> {
    fun findAllByAccountIdIn(accountIds: Collection<Long>): List<LinkJpaEntity>

    fun findAllByAccountId(accountId: Long): List<LinkJpaEntity>

    fun countByAccountId(accountId: Long): Long
}
