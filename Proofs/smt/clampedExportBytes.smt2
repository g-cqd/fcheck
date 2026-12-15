; id: clampedExportBytes
; claim: formal contract and trap-freedom proof for AemiFormalEngine.clampedExportBytes(_:)
; expect: sat unsat unsat
(set-logic QF_BV)
(declare-const |requested| (_ BitVec 64))

; obligation: clampedExportBytes_non_vacuity (preconditions of `AemiFormalEngine.clampedExportBytes(_:)` are satisfiable (non-vacuous))
(push)
(assert true)
(check-sat)
(pop)

; obligation: clampedExportBytes_ensures_1 (postcondition `result >= 1024` holds on all exit paths)
(push)
(assert (or (and (bvslt |requested| (_ bv1024 64)) (not (bvsge (_ bv1024 64) (_ bv1024 64)))) (and (and (not (bvslt |requested| (_ bv1024 64))) (bvsgt |requested| (_ bv1073741824 64))) (not (bvsge (_ bv1073741824 64) (_ bv1024 64)))) (and (and (not (bvslt |requested| (_ bv1024 64))) (not (bvsgt |requested| (_ bv1073741824 64)))) (not (bvsge |requested| (_ bv1024 64))))))
(check-sat)
(pop)

; obligation: clampedExportBytes_ensures_2 (postcondition `result <= 1_073_741_824` holds on all exit paths)
(push)
(assert (or (and (bvslt |requested| (_ bv1024 64)) (not (bvsle (_ bv1024 64) (_ bv1073741824 64)))) (and (and (not (bvslt |requested| (_ bv1024 64))) (bvsgt |requested| (_ bv1073741824 64))) (not (bvsle (_ bv1073741824 64) (_ bv1073741824 64)))) (and (and (not (bvslt |requested| (_ bv1024 64))) (not (bvsgt |requested| (_ bv1073741824 64)))) (not (bvsle |requested| (_ bv1073741824 64))))))
(check-sat)
(pop)
