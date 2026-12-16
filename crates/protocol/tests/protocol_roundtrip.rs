#[cfg(test)]
mod tests {
    use cleantree_protocol::*;
    use std::path::PathBuf;

    #[test]
    fn json_rpc_and_protocol_round_trip() {
        let req = JsonRpcRequest::new(
            1,
            methods::GIT_FORKIT_PREVIEW,
            serde_json::to_value(ForkItRequest {
                repo_url: "https://github.com/octocat/Hello-World".into(),
                target_parent_dir: PathBuf::from("/Volumes/justin-ssd-4tb/projects"),
                folder_name: None,
                fork_on_github: false,
                create_local_symlink_at: Some(PathBuf::from("/Users/example/Projects/Hello-World")),
                travel_policy: TravelPolicy::GitMirror,
                worker_profile: Some(WorkerProfile::KnowledgeWorker),
                dry_run: true,
            })
            .unwrap(),
        );
        let serialized = serde_json::to_string(&req).unwrap();
        let decoded: JsonRpcRequest = serde_json::from_str(&serialized).unwrap();
        assert_eq!(decoded.method, methods::GIT_FORKIT_PREVIEW);

        let sync_state = TravelSyncState::Diverged {
            local_commits: 2,
            external_commits: 1,
        };
        let s = serde_json::to_string(&sync_state).unwrap();
        assert!(s.contains("\"kind\":\"diverged\""));
        let decoded_sync: TravelSyncState = serde_json::from_str(&s).unwrap();
        assert_eq!(decoded_sync, sync_state);
    }
}
