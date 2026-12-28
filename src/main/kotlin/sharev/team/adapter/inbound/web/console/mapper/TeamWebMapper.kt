package sharev.team.adapter.inbound.web.console.mapper

import sharev.team.adapter.inbound.web.console.dto.request.CreateTeamRequest
import sharev.team.adapter.inbound.web.console.dto.request.UpdateTeamRequest
import sharev.team.adapter.inbound.web.console.dto.response.*
import sharev.team.application.port.inbound.command.CreateTeamCommand
import sharev.team.application.port.inbound.command.UpdateTeamInfoCommand
import sharev.team.application.port.inbound.result.CreateTeamResult
import sharev.team.application.port.inbound.result.JoinedTeamResult
import sharev.team.application.port.inbound.result.TeamDetailResult
import sharev.team.application.port.inbound.result.TeamUpdateInfoResult

fun CreateTeamRequest.toCommand(accountId: Long) = CreateTeamCommand(accountId, requireNotNull(title), content)

fun CreateTeamResult.toResponse() = CreateTeamResponse(teamId)

fun UpdateTeamRequest.toCommand(accountId: Long, teamId: Long) =
    UpdateTeamInfoCommand(accountId, teamId, requireNotNull(title), content)

fun JoinedTeamResult.toResponse() = TeamInfoResponse(id, title, content, createdAt, memberRole, headcount)

fun TeamUpdateInfoResult.toResponse() = TeamUpdateInfoResponse(title, content)

fun TeamDetailResult.toResponse() = TeamDetailResponse(
    id = id,
    title = title,
    content = content,
    createdAt = createdAt,
    headcount = headcount,
    certification = certification.name,
    gatherings = gatherings.map { GatheringInfoResponse(it.gatheringId, it.title, it.startAt!!, it.endAt!!, it.place) },
    members = members.map { TeamMemberInfoResponse(it.memberId, it.name, it.email, it.role) },
)
