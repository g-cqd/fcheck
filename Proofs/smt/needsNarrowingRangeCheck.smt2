; id: needsNarrowingRangeCheck
; claim: formal contract and trap-freedom proof for SpecType.needsNarrowingRangeCheck(fromBits:toBits:fromSigned:toSigned:)
; expect: sat unsat unsat
(set-logic QF_BV)
(declare-const |fromBits| (_ BitVec 64))
(declare-const |toBits| (_ BitVec 64))
(declare-const |fromSigned| Bool)
(declare-const |toSigned| Bool)

; obligation: needsNarrowingRangeCheck_non_vacuity (preconditions of `SpecType.needsNarrowingRangeCheck(fromBits:toBits:fromSigned:toSigned:)` are satisfiable (non-vacuous))
(push)
(assert (and (bvsge |fromBits| (_ bv8 64)) (bvsge |toBits| (_ bv8 64))))
(check-sat)
(pop)

; obligation: needsNarrowingRangeCheck_ensures_1 (postcondition `implies(toBits < fromBits, result)` holds on all exit paths)
(push)
(assert (or (and (and (and (bvsge |fromBits| (_ bv8 64)) (bvsge |toBits| (_ bv8 64))) (bvslt |toBits| |fromBits|)) (not (=> (bvslt |toBits| |fromBits|) true))) (and (and (and (and (bvsge |fromBits| (_ bv8 64)) (bvsge |toBits| (_ bv8 64))) (not (bvslt |toBits| |fromBits|))) (not (= |fromSigned| |toSigned|))) (not (=> (bvslt |toBits| |fromBits|) (or (= |toBits| |fromBits|) |fromSigned|)))) (and (and (and (and (bvsge |fromBits| (_ bv8 64)) (bvsge |toBits| (_ bv8 64))) (not (bvslt |toBits| |fromBits|))) (not (not (= |fromSigned| |toSigned|)))) (not (=> (bvslt |toBits| |fromBits|) false)))))
(check-sat)
(pop)

; obligation: needsNarrowingRangeCheck_ensures_2 (postcondition `implies(fromSigned != toSigned && toBits <= fromBits, result)` holds on all exit paths)
(push)
(assert (or (and (and (and (bvsge |fromBits| (_ bv8 64)) (bvsge |toBits| (_ bv8 64))) (bvslt |toBits| |fromBits|)) (not (=> (and (not (= |fromSigned| |toSigned|)) (bvsle |toBits| |fromBits|)) true))) (and (and (and (and (bvsge |fromBits| (_ bv8 64)) (bvsge |toBits| (_ bv8 64))) (not (bvslt |toBits| |fromBits|))) (not (= |fromSigned| |toSigned|))) (not (=> (and (not (= |fromSigned| |toSigned|)) (bvsle |toBits| |fromBits|)) (or (= |toBits| |fromBits|) |fromSigned|)))) (and (and (and (and (bvsge |fromBits| (_ bv8 64)) (bvsge |toBits| (_ bv8 64))) (not (bvslt |toBits| |fromBits|))) (not (not (= |fromSigned| |toSigned|)))) (not (=> (and (not (= |fromSigned| |toSigned|)) (bvsle |toBits| |fromBits|)) false)))))
(check-sat)
(pop)
