/// Reproduce a repository's GitHub Actions pull-request CI locally.
library;

export 'src/api_golden.dart'
    show ApiGoldenCommand, apiGoldenDiff, normalizeApiGolden;
export 'src/app_gate.dart' show AppGate, AppGateStep;
export 'src/artifacts.dart' show LocalArtifactStore;
export 'src/cleanup.dart' show CleanupRegistry;
export 'src/cli.dart' show runLocalCi;
export 'src/coverage/command.dart' show CoverageCommand;
export 'src/deps.dart'
    show
        Deps,
        FleetDependency,
        depsHelp,
        handPinnedFleetEntries,
        parseFleetDependencies;
export 'src/file_length_check.dart'
    show FileLengthCheck, FileLengthIssue, FileLengthKind, FileLengthReport;
export 'src/coverage/exemptions.dart'
    show ExemptRange, ExemptionException, ExemptionPolicy, maskNonCode;
export 'src/coverage/lcov.dart'
    show FileCoverage, LcovFormatException, LcovLine, LcovRecord, LcovReport;
export 'src/init.dart' show ZciInit;
export 'src/janitor/command.dart' show JanitorCommand;
export 'src/janitor/executor.dart'
    show
        JanitorFailure,
        JanitorOutcome,
        RepoOutcome,
        executeJanitorPlan,
        forEachBounded;
export 'src/janitor/github.dart'
    show
        GitHubClient,
        GitHubFailure,
        GitHubReply,
        GitHubRequest,
        GitHubTransport,
        HttpGitHubTransport,
        RateFloorReached,
        RateSnapshot,
        TransportFailure,
        resolveGithubToken;
export 'src/janitor/planner.dart'
    show
        JanitorAction,
        JanitorActionKind,
        JanitorPlan,
        JanitorRepoPlan,
        planJanitor;
export 'src/janitor/report.dart'
    show renderJanitorJson, renderJanitorPlan, renderJanitorSummary;
export 'src/janitor/runs.dart' show WorkflowRun, isoSeconds;
export 'src/manifest_check.dart' show ManifestCheck, ManifestViolation;
export 'src/proof/allowlist.dart' show ProofAllowlist;
export 'src/proof/command.dart' show ProofCheckCommand;
export 'src/proof/exit_protocol.dart' show ExitProtocol;
export 'src/proof/proof_check.dart' show ProofCheck, ProofResult;
export 'src/publish_check.dart' show PublishCheck;
export 'src/workspace_command.dart'
    show ProcessStep, StreamingProcessStep, WorkspaceCommand, WorkspacePackage;
export 'src/expression.dart' show ExpressionContext, evaluateCondition;
export 'src/hooks/command.dart' show HookDefinition, HooksCommand;
export 'src/model.dart'
    show CiConfigError, CiJob, CiStep, CiWorkflow, UnsupportedExpression;
export 'src/plan.dart'
    show MutationScope, PlanBuilder, PlannedJob, WorkflowPlan, mutationScopeOf;
export 'src/progress.dart' show ProgressEvent, ProgressKind;
export 'src/report.dart'
    show
        formatSeconds,
        renderJson,
        renderPlan,
        renderResults,
        renderScopeNotice;
// Issue #335: the one spawn/kill primitive for a whole process group.
export 'src/process_group.dart' show ProcessGroupHandle, spawnProcessGroup;
// Issue #333: expose the train/status/sweep_progress/command_progress
// subsystems through the primary barrel. These root libraries own parts, so
// the exports come from the roots (a part cannot be exported directly —
// `export_of_non_library`).
export 'src/train_plan.dart'
    show
        LocalTrainFs,
        ReleaseKind,
        TrainFs,
        TrainLeft,
        TrainPackage,
        TrainPlan,
        TrainStop,
        TrainTarget,
        exclusionReason,
        isScratchCheckout,
        planVersions,
        tierOf,
        trainExclusions,
        versionRewrites;
export 'src/train_runner.dart'
    show
        HostedTrainRegistry,
        LocalTrainIo,
        PublishAttempt,
        StopOutcome,
        TrainIo,
        TrainRecord,
        TrainRegistry,
        TrainRunner,
        TrainSummary,
        alreadyExistsSince,
        runTrainCommand,
        Pause;
export 'src/sweep_progress.dart'
    show
        ShardProgress,
        ShardState,
        SweepProgress,
        SweepTotals,
        parseEta,
        runSweepProgressCommand,
        sweepRunnerAlive;
export 'src/release_audit.dart'
    show
        ReleaseAudit,
        ReleaseFinding,
        ReleaseVerdict,
        isMemberPubspec,
        pubspecField,
        registryLabel,
        splitPrefixes,
        unpublishable,
        GitStep;
export 'src/status.dart'
    show
        OperationStatus,
        OperationVerdict,
        ProcessSample,
        StatusProbe,
        isProgressEventDocument,
        normalizeStatusDocument,
        parseCpuTime,
        parseElapsed,
        parseProcessTable,
        processTreeCpuTime,
        renderSeconds,
        renderStatusDocument,
        sampleProcessTreeCpu;
export 'src/command_progress.dart'
    show
        CommandCounter,
        CommandProfile,
        LocalRunHandle,
        RunHandle,
        describeLog,
        profileFor,
        readStatusFile,
        runCommand,
        spawnLocal,
        SpawnFn;
export 'src/run_progress.dart' show RunProgress;
export 'src/runner.dart' show JobResult, LocalCiRunner, StepResult;
export 'src/secrets.dart' show SecretMasker, resolveSecrets;
export 'src/version.dart' show engineVersionLine, packageName, packageVersion;
export 'src/tuning.dart'
    show freeDiskMb, optimalParallelism, parseDurationSeconds, totalMemoryBytes;
export 'src/workspace.dart' show JobWorkspace, JobWorktrees;
export 'src/workflow_loader.dart' show WorkflowLoader;
export 'src/zorphy.dart' show ZorphyCommand, zorphyHelp;
