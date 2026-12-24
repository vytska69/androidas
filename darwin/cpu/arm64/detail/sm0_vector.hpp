// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#include "cpu/arm64/cpu_state.hpp"
#include "cpu/arm64/detail/sm0_spill.hpp"

#include <cstdint>

/*
 * SVE and SVE2 outside streaming mode, for programs that were compiled for
 * Armv9 and execute it without asking.
 *
 * Armv9-A implies SVE2, so a compiler that targets it vectorizes ordinary
 * loops and builds constants with SVE, and the program never looks at
 * AT_HWCAP. Android firmware holds such programs: a phone's vendor builds for
 * its own processor, and Google ships some module programs prebuilt that way.
 * No Apple processor has non-streaming SVE, so both engines execute these
 * words here, in portable code, for the vector length of 16 bytes that the
 * vector-length family (sm0_vector_length.hpp) reports. Z_n is then V_n. The
 * predicate registers are CpuState::sve_predicates.
 *
 * They are the SVE and SVE2 words with elements of up to 64 bits, floating
 * point, gathers, scatters and prefetches included. The other SVE words stay
 * UNDEFINED: the first-fault and non-fault loads with FFR, the BFloat16 and
 * cryptographic words, the permutations of quadwords, PMULLB and PMULLT to a
 * quadword, FMMLA, the trigonometric helpers and FEXPA, FCVTX and FLOGB.
 * The virtual CPU keeps advertising no SVE (id_registers.hpp), so a program
 * that asks takes its Advanced SIMD path, which is far faster.
 */

namespace uml::cpu::arm64::detail {

/* Whether the virtual CPU executes SVE word `word` at PSTATE.SM = 0 through
 * execute_sm0_vector(). The words of the vector-length family are not among
 * them: the engines translate those. */
[[nodiscard]] bool sm0_vector_word(std::uint32_t word) noexcept;

/* Whether `word` stores to memory; only for an sm0_vector_word(). */
[[nodiscard]] constexpr bool sm0_vector_store(std::uint32_t word) noexcept
{
	return (word >> 25) == 0x72U;
}

/*
 * Executes `word`, an sm0_vector_word(), on `cpu`, which holds the guest's FP
 * state or defers it (the function makes it accessible). The contract is
 * execute_sm0_spill()'s: an access is all or nothing, a fault leaves every
 * register as it was, the exclusive monitor is untouched but for what
 * Sm0Memory::stored() does, and PC is not changed. NZCV is CpuState's. Any
 * other word is a fatal error that changes nothing.
 */
[[nodiscard]] Sm0Result execute_sm0_vector(CpuState &cpu, std::uint32_t word,
	Sm0Memory &memory) noexcept;

} // namespace uml::cpu::arm64::detail
