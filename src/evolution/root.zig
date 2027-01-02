const std = @import("std");

pub const MODULE_NAME = "evolution";

pub const experience = @import("experience.zig");
pub const learner = @import("learner.zig");
pub const improvement = @import("improvement.zig");
pub const gate = @import("gate.zig");
pub const ledger = @import("ledger.zig");
pub const versioning = @import("versioning.zig");
pub const pairwise = @import("pairwise.zig");
pub const fs_adapter = @import("fs_adapter.zig");

pub const Experience = experience.Experience;
pub const ExperienceOutcome = experience.ExperienceOutcome;
pub const ExperienceStore = experience.ExperienceStore;
pub const NativeExperienceStore = experience.NativeExperienceStore;
pub const Learner = learner.Learner;
pub const Insight = learner.Insight;
pub const SimpleLearner = learner.SimpleLearner;
pub const SelfImprovementLoop = improvement.SelfImprovementLoop;
pub const ImprovementProposal = improvement.ImprovementProposal;
pub const ImprovementEvaluator = improvement.ImprovementEvaluator;
pub const ImprovementConfig = improvement.ImprovementConfig;
pub const ImprovementReport = improvement.ImprovementReport;
pub const ProposalRecord = improvement.ProposalRecord;
pub const ProposalStatus = improvement.ProposalStatus;
pub const EvaluationOutcome = improvement.EvaluationOutcome;
pub const StopReason = improvement.StopReason;
pub const HistoricalRateEvaluator = improvement.HistoricalRateEvaluator;
pub const outcomeFromGate = improvement.outcomeFromGate;

pub const PromotionPolicy = gate.Policy;
pub const CaseComparison = gate.CaseComparison;
pub const PromotionInput = gate.Input;
pub const PromotionStage = gate.Stage;
pub const PromotionDecision = gate.Decision;
pub const TwoStageGate = gate.TwoStageGate;

pub const Ledger = ledger.Ledger;
pub const LedgerEntry = ledger.LedgerEntry;
pub const LedgerEntryKind = ledger.EntryKind;
pub const LedgerError = ledger.LedgerError;
pub const RecoveryOptions = ledger.RecoveryOptions;
pub const RecoveredRun = ledger.RecoveredRun;
pub const RecoveryReport = ledger.RecoveryReport;

pub const ChangeRegistry = versioning.ChangeRegistry;
pub const ChangeInput = versioning.ChangeInput;
pub const ChangeVersion = versioning.VersionRecord;
pub const ChangeRegisterOutcome = versioning.RegisterOutcome;
pub const RollbackGuard = versioning.RollbackGuard;
pub const ChangeRegistryLoadError = versioning.LoadError;
pub const ChangeRegistryMutationError = versioning.MutationError;
pub const ChangeRegistryActivationError = versioning.ActivationError;

pub const EvalSplit = pairwise.EvalSplit;
pub const EvalCase = pairwise.EvalCase;
pub const LabelOrder = pairwise.LabelOrder;
pub const BallotChoice = pairwise.BallotChoice;
pub const BallotMargin = pairwise.BallotMargin;
pub const JudgeVote = pairwise.JudgeVote;
pub const JudgeSubmission = pairwise.JudgeSubmission;
pub const PairwiseMode = pairwise.PairwiseMode;
pub const PairwiseVerdict = pairwise.PairwiseVerdict;
pub const PairwiseGain = pairwise.PairwiseGain;
pub const PairwiseCaseResult = pairwise.PairwiseCaseResult;
pub const PairwiseInput = pairwise.PairwiseInput;
pub const PairwiseCaseOutcome = pairwise.PairwiseCaseOutcome;
pub const PairwiseResult = pairwise.PairwiseResult;
pub const PairwiseError = pairwise.PairwiseError;
pub const PairwiseGate = pairwise.PairwiseGate;
pub const PairingPlan = pairwise.PairingPlan;
pub const PairingError = pairwise.PairingError;
pub const keyPathInsideOutput = pairwise.keyPathInsideOutput;

pub const FileTreeSnapshot = fs_adapter.FileTreeSnapshot;
pub const SnapshotOptions = fs_adapter.SnapshotOptions;
pub const SnapshotReport = fs_adapter.SnapshotReport;
pub const RestoreReport = fs_adapter.RestoreReport;
pub const SnapshotError = fs_adapter.SnapshotError;
pub const BlindMaterialAdapter = fs_adapter.BlindMaterialAdapter;
pub const BlindMaterialOptions = fs_adapter.BlindMaterialOptions;
pub const BlindMaterialReport = fs_adapter.BlindMaterialReport;
pub const BlindMaterialError = fs_adapter.BlindMaterialError;
pub const defaultBlindExcludeNames = fs_adapter.defaultBlindExcludeNames;

pub const ModuleStage = enum { scaffold, evolving, stable };
pub const MODULE_STAGE: ModuleStage = .evolving;

test {
    std.testing.refAllDecls(@This());
}
