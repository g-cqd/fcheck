; id: clampedSymbolicBitWidth
; claim: formal contract and trap-freedom proof for AemiFormalEngine.clampedSymbolicBitWidth(_:)
; expect: sat unsat unsat
(set-logic QF_BV)
(declare-const |bits| (_ BitVec 64))

; obligation: clampedSymbolicBitWidth_non_vacuity (preconditions of `AemiFormalEngine.clampedSymbolicBitWidth(_:)` are satisfiable (non-vacuous))
(push)
(assert true)
(check-sat)
(pop)

; obligation: clampedSymbolicBitWidth_ensures_1 (postcondition `result >= 4` holds on all exit paths)
(push)
(assert (or (and (bvslt |bits| (_ bv4 64)) (not (bvsge (_ bv4 64) (_ bv4 64)))) (and (and (not (bvslt |bits| (_ bv4 64))) (bvsgt |bits| (_ bv64 64))) (not (bvsge (_ bv64 64) (_ bv4 64)))) (and (and (not (bvslt |bits| (_ bv4 64))) (not (bvsgt |bits| (_ bv64 64)))) (not (bvsge |bits| (_ bv4 64))))))
(check-sat)
(pop)

; obligation: clampedSymbolicBitWidth_ensures_2 (postcondition `result <= 64` holds on all exit paths)
(push)
(assert (or (and (bvslt |bits| (_ bv4 64)) (not (bvsle (_ bv4 64) (_ bv64 64)))) (and (and (not (bvslt |bits| (_ bv4 64))) (bvsgt |bits| (_ bv64 64))) (not (bvsle (_ bv64 64) (_ bv64 64)))) (and (and (not (bvslt |bits| (_ bv4 64))) (not (bvsgt |bits| (_ bv64 64)))) (not (bvsle |bits| (_ bv64 64))))))
(check-sat)
(pop)
