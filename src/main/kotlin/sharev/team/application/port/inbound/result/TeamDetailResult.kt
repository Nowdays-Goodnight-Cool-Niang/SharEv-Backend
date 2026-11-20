package sharev.team.application.port.inbound.result

import sharev.team.domain.model.TeamCertification
import java.time.LocalDateTime
import java.util.*

data class TeamDetailResult(
    val id: Long,
    val title: String?,
    val content: String?,
    val createdAt: LocalDateTime?,
    val headcount: Int,
    val certification: TeamCertification,
    val gatherings: List<GatheringInfoResult>,
    val members: List<TeamMemberInfoResult>,
)

data class GatheringInfoResult(
    val gatheringId: UUID,
    val title: String,
    val startAt: LocalDateTime?,
    val endAt: LocalDateTime?,
    val place: String?,
)

data class TeamMemberInfoResult(
    val memberId: Long,
    val name: String,
    val email: String,
    val role: String,
)
