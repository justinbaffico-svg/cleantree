import Foundation
import Testing
@testable import CleanTreeKit

@Suite("ProtocolModels JSON Round-Trip")
struct ProtocolModelsTests {
    @Test("TravelSyncState tagged enum encodes and decodes matching Rust schema")
    func travelSyncStateRoundTrip() throws {
        let state = TravelSyncState.diverged(localCommits: 3, externalCommits: 2)
        let data = try JSONEncoder().encode(state)
        let json = String(data: data, encoding: .utf8)!
        #expect(json.contains("\"kind\":\"diverged\""))
        #expect(json.contains("\"local_commits\":3"))
        let decoded = try JSONDecoder().decode(TravelSyncState.self, from: data)
        #expect(decoded == state)
    }

    @Test("ForkItRequest matches Rust snake_case wire format")
    func forkItRequestRoundTrip() throws {
        let req = ForkItRequest(
            repoUrl: "https://github.com/octocat/Hello-World",
            targetParentDir: "/Volumes/justin-ssd-4tb/projects",
            travelPolicy: .gitMirror,
            workerProfile: .knowledgeWorker,
            dryRun: true
        )
        let data = try JSONEncoder().encode(req)
        let decoded = try JSONDecoder().decode(ForkItRequest.self, from: data)
        #expect(decoded == req)
    }

    @Test("WorkerProfile and GitHygieneRecommendation decode Rust JSON")
    func workerProfileAndGitHygieneDecode() throws {
        let sampleJSON = """
        {
          "repo_path": "/tmp/notes",
          "profile": "knowledge_worker",
          "heavy_binary_bytes": 1500000,
          "heavy_binary_paths": ["/tmp/notes/photo.jpg"],
          "suggested_gitignore_entries": ["*.jpg", "media-offload/"],
          "suggested_media_offload_dir": "/tmp/notes-media",
          "summary": "Knowledge Worker: 1.4 MiB heavy media"
        }
        """.data(using: .utf8)!
        let decoded = try JSONDecoder().decode(GitHygieneRecommendation.self, from: sampleJSON)
        #expect(decoded.profile == .knowledgeWorker)
        #expect(decoded.heavyBinaryBytes == 1_500_000)
        #expect(decoded.suggestedMediaOffloadDir == "/tmp/notes-media")
    }
}
