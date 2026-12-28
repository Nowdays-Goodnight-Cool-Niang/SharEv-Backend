package sharev.account.adapter.outbound.jpa.repository

import org.springframework.data.jpa.repository.JpaRepository
import org.springframework.transaction.annotation.Transactional
import sharev.account.adapter.outbound.jpa.entity.OAuthAccountJpaEntity
import sharev.account.adapter.outbound.jpa.entity.OAuthAccountJpaEntityId

@Transactional(readOnly = true)
interface OAuthAccountRepository : JpaRepository<OAuthAccountJpaEntity, OAuthAccountJpaEntityId> {
}
