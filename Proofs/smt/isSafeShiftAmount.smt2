; id: isSafeShiftAmount
; claim: formal contract and trap-freedom proof for SpecType.isSafeShiftAmount(_:bits:)
; expect: sat unsat unsat
(set-logic QF_BV)
(declare-const |amount| (_ BitVec 64))
(declare-const |bits| (_ BitVec 64))

; obligation: isSafeShiftAmount_non_vacuity (preconditions of `SpecType.isSafeShiftAmount(_:bits:)` are satisfiable (non-vacuous))
(push)
(assert (and (bvsge |bits| (_ bv8 64)) (bvsle |bits| (_ bv64 64))))
(check-sat)
(pop)

; obligation: isSafeShiftAmount_ensures_1 (postcondition `implies(result, amount >= 0 && amount < bits)` holds on all exit paths)
(push)
(assert (and (and (bvsge |bits| (_ bv8 64)) (bvsle |bits| (_ bv64 64))) (not (=> (and (bvsge |amount| (_ bv0 64)) (bvslt |amount| |bits|)) (and (bvsge |amount| (_ bv0 64)) (bvslt |amount| |bits|))))))
(check-sat)
(pop)

; obligation: isSafeShiftAmount_ensures_2 (postcondition `implies(amount < 0 || amount >= bits, !result)` holds on all exit paths)
(push)
(assert (and (and (bvsge |bits| (_ bv8 64)) (bvsle |bits| (_ bv64 64))) (not (=> (or (bvslt |amount| (_ bv0 64)) (bvsge |amount| |bits|)) (not (and (bvsge |amount| (_ bv0 64)) (bvslt |amount| |bits|)))))))
(check-sat)
(pop)
