import Foundation
import HarnessKit

package struct Seat: Codable, Hashable, Sendable {
    package let cli: HarnessID
    package let model: String?

    package init(_ cli: HarnessID, model: String? = nil) {
        self.cli = cli
        self.model = model
    }
}

package struct WorkflowCard: Codable, Equatable, Identifiable, Sendable {
    package let id: UUID
    package let repository: String
    package let branch: String
    package let goal: String
    package let paths: [String]
    package let agents: [Seat]
    package let planner: Seat
    package let reviewer: Seat
    package var rounds = 2
    package var deadline = Date().addingTimeInterval(3600)
    package var priority = 0
    package var dependsOn: [UUID] = []
    package var authorizeModels = false
    package var issue: Int?

    package init(id: UUID = UUID(), repository: String, branch: String, goal: String,
                 paths: [String], agents: [Seat], planner: Seat, reviewer: Seat) {
        self.id = id
        self.repository = repository
        self.branch = branch
        self.goal = goal
        self.paths = paths
        self.agents = agents
        self.planner = planner
        self.reviewer = reviewer
    }

    package static func allowedPath(_ path: String) -> Bool {
        let parts = path.lowercased().split(separator: "/", omittingEmptySubsequences: false)
        return !path.isEmpty && path.utf8.count < 1024 && !path.hasPrefix("-")
            && path.unicodeScalars.allSatisfy { !CharacterSet.controlCharacters.contains($0) }
            && parts.allSatisfy {
                !["", ".", "..", ".git", ".gitmodules", ".ssh", ".aws", ".env", ".netrc", "credentials.json"].contains($0)
                    && !$0.hasPrefix(".env.") && !$0.hasSuffix(".pem") && !$0.hasSuffix(".key")
            }
    }
}

package enum WorkflowPhase: String, Codable, Sendable {
    case queued, preparing, racing, finalCheck, waitingPermission, paused, blocked
    case reintegrating, ready, delivering, delivered, cancelled, exhausted, alreadySatisfied

    package var finished: Bool {
        [.delivered, .cancelled, .exhausted, .alreadySatisfied].contains(self)
    }
    package var running: Bool {
        [.preparing, .racing, .finalCheck, .reintegrating, .delivering].contains(self)
    }
    package var dependencyUnavailable: Bool { self == .cancelled || self == .exhausted }
}

package struct PermissionRequest: Codable, Equatable, Sendable {
    package let id: UUID
    package let scope: String
    package let digest: String
    package let expiresAt: Date

    package init(id: UUID, scope: String, digest: String, expiresAt: Date) {
        self.id = id
        self.scope = scope
        self.digest = digest
        self.expiresAt = expiresAt
    }
}

package struct VerifiedHead: Codable, Equatable, Sendable {
    package let runID: UUID
    package let epoch: Int
    package let base: String
    package let candidate: String
    package let planID: String
    package let evidenceDigest: String
    package let reviewID: UUID

    package init(runID: UUID, epoch: Int, base: String, candidate: String, planID: String,
                 evidenceDigest: String, reviewID: UUID) {
        self.runID = runID
        self.epoch = epoch
        self.base = base
        self.candidate = candidate
        self.planID = planID
        self.evidenceDigest = evidenceDigest
        self.reviewID = reviewID
    }
}

package struct AttemptView: Codable, Equatable, Identifiable, Sendable {
    package let id: UUID
    package let epoch: Int
    package let round: Int
    package let producer: String
    package var oid: String?
    package var passed = false
    package var summary = ""

    package init(id: UUID, epoch: Int, round: Int, producer: String) {
        self.id = id
        self.epoch = epoch
        self.round = round
        self.producer = producer
    }
}

package enum DeliveryKind: String, Codable, Sendable { case fastForward, pullRequest, mergePullRequest }

package struct WorkflowRun: Codable, Equatable, Identifiable, Sendable {
    package let id: UUID
    package let card: WorkflowCard
    package let createdAt: Date
    package var revision = 1
    package var phase = WorkflowPhase.queued
    package var detail = ""
    package var epoch = 0
    package var base = ""
    package var checkpoint = ""
    package var round = 0
    package var calls = 0
    package var attempts: [AttemptView] = []
    package var permission: PermissionRequest?
    package var verified: VerifiedHead?
    package var published: String?
    package var destination: String?
    package var uncertainDelivery = false
    package var deliveryOptions: [DeliveryKind] = []

    package var canRefreshDelivery: Bool {
        phase == .ready && verified != nil && deliveryOptions.isEmpty && !uncertainDelivery
    }

    package init(_ card: WorkflowCard) {
        id = UUID()
        self.card = card
        createdAt = Date()
    }
}

package enum PermissionDecision: String, Codable, Sendable { case allowOnce, deny }

package enum WorkflowAction: Codable, Sendable {
    case pause, resume, cancel
    case decidePermission(id: UUID, digest: String, decision: PermissionDecision)
    case deliver(DeliveryKind, VerifiedHead)
}

package enum WorkflowCommand: Codable, Sendable {
    case enqueue(WorkflowCard)
    case control(id: UUID, revision: Int, action: WorkflowAction)
}

package struct WorkflowCursor: Codable, Equatable, Sendable {
    package let store: UUID
    package let sequence: Int64

    package init(store: UUID, sequence: Int64) {
        self.store = store
        self.sequence = sequence
    }
}

package struct BoardPage: Codable, Sendable {
    package let runs: [WorkflowRun]
    package let cursor: WorkflowCursor
    package let reset: Bool
    package let more: Bool

    package init(runs: [WorkflowRun], cursor: WorkflowCursor, reset: Bool, more: Bool) {
        self.runs = runs
        self.cursor = cursor
        self.reset = reset
        self.more = more
    }
}

package enum Artifact: Codable, Sendable, Equatable { case diff(UUID?), log }

package enum WorkflowRequest: Codable, Sendable {
    case connect
    case changes(WorkflowCursor?)
    case send(UUID, WorkflowCommand)
    case receipt(UUID, digest: String? = nil)
    case read(UUID, revision: Int, Artifact, offset: Int)
    case reconcile(UUID, revision: Int)
    case prepareStop(UUID, upgrade: Bool)
}

package enum WorkflowReply: Codable, Sendable {
    case connected([HarnessID])
    case board(BoardPage)
    case receipt(UUID?)
    case chunk(Data, more: Bool)
    case stopped
    case failed(String)
}

package struct WorkflowError: LocalizedError, Equatable, Sendable {
    package let message: String
    package init(_ message: String) { self.message = message }
    package var errorDescription: String? { message }
}
