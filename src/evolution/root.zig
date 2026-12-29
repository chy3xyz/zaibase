const std = @import("std");

pub const MODULE_NAME = "evolution";

pub const experience = @import("experience.zig");
pub const learner = @import("learner.zig");
pub const improvement = @import("improvement.zig");
pub const gate = @import("gate.zig");
pub const ledger = @import("ledger.zig");
pub const versioning = @import("versioning.zig");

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

pub const ModuleStage = enum { scaffold, evolving, stable };
pub const MODULE_STAGE: ModuleStage = .evolving;

test {
    std.testing.refAllDecls(@This());
}
