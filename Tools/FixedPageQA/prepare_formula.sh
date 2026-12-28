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
cat ../../../Tools/FixedPageQA/PBRTNavigation.swift >> EBookSession.swift
