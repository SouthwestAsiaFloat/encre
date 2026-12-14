import Foundation

/// Deliberately fixed intervals for the offline 0.3 exercise. No FSRS parameters are inferred.
public enum SampleSchedule {
    public static func interval(for grade: ReviewGrade) -> TimeInterval {
        switch grade {
        case .again: 60
        case .hard: 600
        case .good: 86_400
        case .easy: 259_200
        }
    }
}
