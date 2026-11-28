package sharev.feedback.adapter.outbound.jpa.repository

import org.springframework.data.jpa.repository.JpaRepository
import org.springframework.transaction.annotation.Transactional

@Transactional(readOnly = true)
interface FeedbackRepository : JpaRepository<sharev.feedback.adapter.outbound.jpa.entity.FeedbackJpaEntity, Long> {
}
