import LeverageKit

/// Owner options used when an older tool reply supplies only its blocker.
enum BuilderSolutionCopy {
    static let question = [
        QuestionSolution(text: "Try again with the instructions already on the task."),
        QuestionSolution(text: "Wait for me to add the missing details to the task."),
    ]
    static let access = [
        AccessSolution(text: "I've granted the requested access.", settles: true),
        AccessSolution(text: "I'm arranging the access. Keep the request open.", settles: false),
    ]
}
