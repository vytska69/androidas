// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#include "cpu/arm64/detail/sm0_spill.hpp"
#include "cpu/arm64/detail/sm0_vector.hpp"
#include "cpu/arm64/detail/sm0_vector_length.hpp"

#include <cstdint>

/*
 * The SVE words both engines hand to portable code at PSTATE.SM = 0: every
 * word of sm0_vector.hpp, and the spill words of a predicate register, whose
 * state no engine keeps in a host register. An engine asks sm0_semantic_word()
 * while it translates and calls execute_sm0_word() when the word runs.
 */

namespace uml::cpu::arm64::detail {

/* Whether `word`, at PSTATE.SM = 0, runs through execute_sm0_word(). The
 * family's other words, which the engines translate, are not among them. */
[[nodiscard]] inline bool sm0_semantic_word(std::uint32_t word) noexcept
{
	if (const auto spill = sm0_spill_access(word))
		return spill->predicate;
	return !sm0_vector_length_word(word) && sm0_vector_word(word);
}

/* Whether an sm0_semantic_word() stores to memory. */
[[nodiscard]] constexpr bool sm0_semantic_store(std::uint32_t word) noexcept
{
	if (const auto spill = sm0_spill_access(word))
		return spill->store;
	return sm0_vector_store(word);
}

/* Executes an sm0_semantic_word() under execute_sm0_vector()'s contract and
 * brings CpuState::sve_live up to date. */
[[nodiscard]] inline Sm0Result execute_sm0_word(CpuState &cpu,
	std::uint32_t word, Sm0Memory &memory) noexcept
{
	const auto result = sm0_spill_word(word) ?
		execute_sm0_spill(cpu, word, memory) :
		execute_sm0_vector(cpu, word, memory);
	cpu.note_sve_predicates();
	return result;
}

} // namespace uml::cpu::arm64::detail
