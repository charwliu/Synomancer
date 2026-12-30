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
sed -i '' '/func configure(_ next: EBookPageView) {/a\
            FormulaProbe.page = next
' EBookPageView.swift
sed -i '' '/private func updateFocus(at position: CGPoint, edgePosition: CGPoint) {/a\
        FormulaProbe.callbacks += 1
' EBookReadingSurface.swift
sed -i '' '/^        let id = view.scheduler.begin(/i\
        drawable.addPresentedHandler { item in guard item.presentedTime > 0 else { return }; Task { @MainActor in FormulaProbe.presented += 1 } }
' EBookAnimationSurface.swift
cat ../../../Tools/FixedPageQA/PBRTNavigation.swift >> EBookSession.swift
