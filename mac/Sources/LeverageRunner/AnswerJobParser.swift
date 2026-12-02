import LeverageKit

enum AnswerJobParser {
    static func parse(_ text: String, nonce: String, solutionCount: Int = 0) -> QuestionJobResult? {
        let frame = FramedOutput(text, nonce: nonce)
        let passes = frame.positions(JobPrompts.passOnMarker(nonce))
        let begins = frame.positions(JobPrompts.answerBegin(nonce))
        let ends = frame.positions(JobPrompts.answerEnd(nonce))
        let bases = frame.fields(JobPrompts.basisMarker(nonce))

        if !passes.isEmpty {
            guard passes.count == 1, begins.isEmpty, ends.isEmpty, bases.isEmpty else { return nil }
            let indices = frame.fields(JobPrompts.recommendMarker(nonce))
            let reasons = frame.fields(JobPrompts.reasonMarker(nonce))
            if (2...3).contains(solutionCount), indices.count == 1, reasons.count == 1,
               passes[0] < indices[0].line, indices[0].line < reasons[0].line,
               let index = Int(indices[0].value), (1...solutionCount).contains(index),
               let reason = frame.recommendationReason(nonce: nonce) {
                return QuestionJobResult(outcome: .passedOn, recommendedSolution: .init(index: index, reason: reason))
            }
            return QuestionJobResult(outcome: .passedOn)
        }

        guard begins.count == 1, ends.count == 1, bases.count == 1,
              let begin = begins.first, let end = ends.first, begin < end,
              let field = bases.first, end < field.line,
              let basis = QuestionJobBasis(rawValue: field.value.lowercased())
        else { return nil }

        let body = frame.lines[(begin + 1)..<end].joined(separator: "\n")
        let answer = FramedOutput.limited(body, to: QuestionJobResult.answerLimit)
        guard !answer.isEmpty else { return nil }
        return QuestionJobResult(outcome: .answered, answer: answer, basis: basis)
    }
}
