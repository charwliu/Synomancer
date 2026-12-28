#!/bin/bash
# Called only inside motion.sh's isolated worktree.
set -euo pipefail
cp Tools/FixedPageQA/FormulaReader.swift Applications/Synomancer/
sed -i '' 's/        SynomancerApp.main()/        FormulaReader.main()/' Applications/Synomancer/SynomancerApp.swift
sed -i '' 's/com.synomancer.notebook$/com.synomancer.ebook.formula.qa/' Configurations/App.xcconfig
cd Applications/Synomancer/Reader
cat >>EBookPageView.swift <<'SW'

extension EBookPageView {
    func formulaTap(_ point: CGPoint) { hit(point) }
}
SW
sed -i '' '/func configure(_ next: EBookPageView, covered: Bool) {/a\
            FormulaProbe.page = next; FormulaProbe.covered = covered
/override func draw(_ rect: CGRect) {/a\
            FormulaProbe.draws += 1
' EBookPageView.swift
sed -i '' '/private func updateFocus(at position: CGPoint, edgePosition: CGPoint) {/a\
        FormulaProbe.callbacks += 1
' EBookReadingSurface.swift
sed -i '' '/^        command.present(drawable)/i\
        drawable.addPresentedHandler { _ in Task { @MainActor in FormulaProbe.presented += 1 } }
' EBookAnimationSurface.swift
cat >>EBookSession.swift <<'SW'

extension EBookSession {
    func showEquation() async throws {
        guard let section = spineByPath.first(where: { $0.key.hasSuffix("chapter001.xhtml") })?.value.first else { throw CocoaError(.fileReadNoSuchFile) }
        _ = try await move(to: Address(section: section, offset: 0), token: navigationID, reading: true)
        guard let chapter = layout?.chapter else { throw CocoaError(.fileReadCorruptFile) }
        let equation = (chapter.text.string as NSString).range(of: "x2 + y2 + z2")
        guard equation.location != NSNotFound else { throw CocoaError(.fileReadCorruptFile) }
        _ = try await move(to: Address(section: section, offset: equation.location), token: navigationID, reading: true)
    }
}
SW
