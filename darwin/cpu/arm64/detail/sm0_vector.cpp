// SPDX-License-Identifier: GPL-2.0-or-later
#include "cpu/arm64/detail/sm0_vector.hpp"

#include "cpu/arm64/detail/sm0_vector_float.hpp"
#include "cpu/arm64/detail/sm0_vector_integer.hpp"
#include "cpu/arm64/detail/sm0_vector_machine.hpp"
#include "cpu/arm64/detail/sm0_vector_memory.hpp"
#include "cpu/arm64/sve_profile.hpp"

#include <algorithm>
#include <bit>
#include <optional>

/*
 * One table (`rows`) names every word this file executes and its handler, so
 * a word is recognized exactly when it has one. A handler decodes the fields
 * its row leaves open. Fields the architecture reserves are part of a row's
 * mask, or excluded by its sizes or its extra condition.
 *
 * MOVPRFX is a move of its own, which the architecture allows. At this vector
 * length no register has bits above V_n, so nothing is cleared beyond it.
 */

namespace uml::cpu::arm64::detail {

namespace {

using namespace sm0;
namespace fp = sm0::floating;
namespace mem = sm0::memory_access;
using sm0::memory_access::Contiguous;
using sm0::memory_access::Offsets;

constexpr u32 all_lanes = 0xffffU;

/* Merges the active elements of `value` into Zd. */
void merge(Machine &m, u32 word, const Vector &value, unsigned size) noexcept
{
	m.set_z(rd(word), select(m.p(pg(word)), value, m.z(rd(word)), size));
}

/* A scalar result in V_d, whose other bits clear. */
void set_scalar(Machine &m, unsigned index, u64 value, unsigned size) noexcept
{
	Vector result;
	result.set_element(0, size, value);
	m.set_z(index, result);
}

/* ---- Integer arithmetic ---- */

/* Zdn = Zdn op Zm, merging. */
template<Binary operation>
void predicated(Machine &m, u32 word) noexcept
{
	const unsigned size = size_of(word);
	merge(m, word, map<operation>(m.z(rd(word)), m.z(rn(word)), size), size);
}

/* Zd = op(Zn), merging. */
template<Unary operation>
void predicated_unary(Machine &m, u32 word) noexcept
{
	const unsigned size = size_of(word);
	merge(m, word, map<operation>(m.z(rn(word)), size), size);
}

/* Zda op= Zn, Zm, merging: MLA and MLS. */
template<Ternary operation>
void predicated_accumulate(Machine &m, u32 word) noexcept
{
	const unsigned size = size_of(word);
	merge(m, word, map<operation>(m.z(rd(word)), m.z(rn(word)),
		m.z(rm(word)), size), size);
}

/* Zdn = Za op Zdn, Zm, merging: MAD and MSB, with Za in the Zn field. */
template<Ternary operation>
void predicated_multiply_add(Machine &m, u32 word) noexcept
{
	const unsigned size = size_of(word);
	merge(m, word, map<operation>(m.z(rn(word)), m.z(rd(word)),
		m.z(rm(word)), size), size);
}

template<Binary operation>
void unpredicated(Machine &m, u32 word) noexcept
{
	m.set_z(rd(word), map<operation>(m.z(rn(word)), m.z(rm(word)),
		size_of(word)));
}

/* Zda op= Zn, Zm. */
template<Ternary operation>
void unpredicated_accumulate(Machine &m, u32 word) noexcept
{
	m.set_z(rd(word), map<operation>(m.z(rd(word)), m.z(rn(word)),
		m.z(rm(word)), size_of(word)));
}

/* The bitwise forms, whose size field is an opcode. */
template<Binary operation>
void bitwise(Machine &m, u32 word) noexcept
{
	m.set_z(rd(word), map<operation>(m.z(rn(word)), m.z(rm(word)), 3));
}
/* Zdn = op(Zdn, Zm, Zk), with Zk in the Zn field. */
template<Ternary operation>
void bitwise_ternary(Machine &m, u32 word) noexcept
{
	m.set_z(rd(word), map<operation>(m.z(rd(word)), m.z(rm(word)),
		m.z(rn(word)), 3));
}

/* Zm's element that a by-element word names, in every element. */
[[nodiscard]] unsigned indexed_size(u32 word) noexcept
{
	return std::max(1U, size_of(word));
}
template<Binary operation>
void unpredicated_indexed(Machine &m, u32 word) noexcept
{
	m.set_z(rd(word), map<operation>(m.z(rn(word)), fp::indexed(m, word),
		indexed_size(word)));
}
template<Ternary operation>
void accumulate_indexed(Machine &m, u32 word) noexcept
{
	m.set_z(rd(word), map<operation>(m.z(rd(word)), m.z(rn(word)),
		fp::indexed(m, word), indexed_size(word)));
}

/* Pairs of Zdn in the even elements and of Zm in the odd ones, merging. */
template<Binary operation>
void pairwise(Machine &m, u32 word) noexcept
{
	const unsigned size = size_of(word);
	const Vector n = m.z(rd(word));
	const Vector o = m.z(rn(word));
	Vector result;
	for (unsigned e = 0; e < (vector_size >> size); ++e) {
		const Vector &source = (e & 1U) == 0U ? n : o;
		result.set_element(e, size, operation(
			source.element(e & ~1U, size),
			source.element(e | 1U, size), 8U << size));
	}
	merge(m, word, result, size);
}

/* The neutral element of a reduction, which depends on the width. */
enum class Neutral : u8 { zero, ones, least_signed, greatest_signed };

[[nodiscard]] constexpr u64 neutral_element(Neutral neutral, unsigned w)
	noexcept
{
	switch (neutral) {
	case Neutral::zero: return 0;
	case Neutral::ones: return mask(w);
	case Neutral::least_signed: return u64{1} << (w - 1U);
	default: return mask(w - 1U);
	}
}
/* The reductions to a scalar. */
template<Binary operation, Neutral neutral>
void reduce(Machine &m, u32 word) noexcept
{
	const unsigned size = size_of(word);
	const unsigned w = 8U << size;
	const u32 governing = m.p(pg(word));
	const Vector n = m.z(rn(word));
	u64 result = neutral_element(neutral, w);
	for (unsigned e = 0; e < (vector_size >> size); ++e)
		if (active(governing, e, size))
			result = operation(result, n.element(e, size), w);
	set_scalar(m, rd(word), result, size);
}

/* SADDV and UADDV, always to 64 bits. */
template<bool is_signed>
void reduce_add(Machine &m, u32 word) noexcept
{
	const unsigned size = size_of(word);
	const u32 governing = m.p(pg(word));
	const Vector n = m.z(rn(word));
	u64 sum = 0;
	for (unsigned e = 0; e < (vector_size >> size); ++e)
		if (active(governing, e, size)) {
			const u64 value = n.element(e, size);
			sum += is_signed ?
				static_cast<u64>(sx(value, 8U << size)) : value;
		}
	set_scalar(m, rd(word), sum, 3);
}

/* ---- Shifts ---- */

/* An immediate shift's element size and amount, from tsz:imm3. */
struct Shift final {
	unsigned size{};
	unsigned amount{};
};
template<bool left>
[[nodiscard]] constexpr Shift shift_of(unsigned immediate7) noexcept
{
	const unsigned size =
		static_cast<unsigned>(std::bit_width(immediate7 >> 3U)) - 1U;
	const unsigned w = 8U << size;
	return {size, left ? immediate7 - w : 2U * w - immediate7};
}
[[nodiscard]] constexpr unsigned shift_field(u32 word) noexcept
{
	return (size_of(word) << 5U) | bits(word, 16, 5);
}
[[nodiscard]] constexpr unsigned predicated_shift_field(u32 word) noexcept
{
	return (size_of(word) << 5U) | bits(word, 5, 5);
}
[[nodiscard]] constexpr bool has_shift(u32 word) noexcept
{
	return (shift_field(word) >> 3U) != 0U;
}
[[nodiscard]] constexpr bool has_predicated_shift(u32 word) noexcept
{
	return (predicated_shift_field(word) >> 3U) != 0U;
}

template<Binary operation, bool left>
void predicated_shift(Machine &m, u32 word) noexcept
{
	const auto [size, amount] =
		shift_of<left>(predicated_shift_field(word));
	merge(m, word, map<operation>(m.z(rd(word)), replicate(amount, size),
		size), size);
}
template<Binary operation, bool left>
void unpredicated_shift(Machine &m, u32 word) noexcept
{
	const auto [size, amount] = shift_of<left>(shift_field(word));
	m.set_z(rd(word), map<operation>(m.z(rn(word)), replicate(amount, size),
		size));
}
template<Ternary operation, bool left>
void accumulate_shift(Machine &m, u32 word) noexcept
{
	const auto [size, amount] = shift_of<left>(shift_field(word));
	m.set_z(rd(word), map<operation>(m.z(rd(word)), m.z(rn(word)),
		replicate(amount, size), size));
}
/* XAR: Zdn = (Zdn ^ Zm) rotated right, with Zm in the Zn field. */
void exclusive_or_rotate(Machine &m, u32 word) noexcept
{
	const auto [size, amount] = shift_of<false>(shift_field(word));
	const unsigned w = 8U << size;
	const Vector n = m.z(rd(word));
	const Vector o = m.z(rn(word));
	Vector result;
	for (unsigned e = 0; e < (vector_size >> size); ++e) {
		const u64 value = n.element(e, size) ^ o.element(e, size);
		result.set_element(e, size, integer::lsr(value, amount, w) |
			integer::lsl(value, w - amount, w));
	}
	m.set_z(rd(word), result);
}

/* The shifts of every element by the doubleword of Zm that holds it. */
template<Binary operation>
[[nodiscard]] Vector wide_shift(const Vector &n, const Vector &o,
	unsigned size) noexcept
{
	Vector result;
	for (unsigned e = 0; e < (vector_size >> size); ++e)
		result.set_element(e, size, operation(n.element(e, size),
			o.element((e << size) >> 3U, 3), 8U << size));
	return result;
}
template<Binary operation>
void predicated_wide_shift(Machine &m, u32 word) noexcept
{
	const unsigned size = size_of(word);
	merge(m, word, wide_shift<operation>(m.z(rd(word)), m.z(rn(word)),
		size), size);
}
template<Binary operation>
void unpredicated_wide_shift(Machine &m, u32 word) noexcept
{
	m.set_z(rd(word), wide_shift<operation>(m.z(rn(word)), m.z(rm(word)),
		size_of(word)));
}

/* ---- Immediates, counts and indices ---- */

/* The imm8 field with its LSL #8. */
[[nodiscard]] constexpr u64 shifted_immediate(u32 word) noexcept
{
	return static_cast<u64>(bits(word, 5, 8)) << (bit(word, 13) ? 8U : 0U);
}
[[nodiscard]] constexpr u64 signed_immediate(u32 word) noexcept
{
	return static_cast<u64>(sx(bits(word, 5, 8), 8))
		<< (bit(word, 13) ? 8U : 0U);
}
/* A byte element has no LSL #8. */
[[nodiscard]] constexpr bool immediate_fits(u32 word) noexcept
{
	return size_of(word) != 0U || !bit(word, 13);
}

/* The immediate is unsigned, for the signed saturations too. */
template<Binary operation>
void arithmetic_immediate(Machine &m, u32 word) noexcept
{
	const unsigned size = size_of(word);
	m.set_z(rd(word), map<operation>(m.z(rd(word)),
		replicate(shifted_immediate(word), size), size));
}
/* The 8-bit immediates without a shift: SMAX, UMAX, SMIN, UMIN, MUL. */
template<Binary operation, bool is_signed>
void small_immediate(Machine &m, u32 word) noexcept
{
	const unsigned size = size_of(word);
	const u64 value = is_signed ?
		static_cast<u64>(sx(bits(word, 5, 8), 8)) : bits(word, 5, 8);
	m.set_z(rd(word), map<operation>(m.z(rd(word)), replicate(value, size),
		size));
}

void duplicate_immediate(Machine &m, u32 word) noexcept
{
	m.set_z(rd(word), replicate(signed_immediate(word), size_of(word)));
}
/* CPY (immediate): P0 to P15 governs, and bit 14 merges. */
void copy_immediate(Machine &m, u32 word) noexcept
{
	const unsigned size = size_of(word);
	m.set_z(rd(word), select(m.p(bits(word, 16, 4)),
		replicate(signed_immediate(word), size),
		bit(word, 14) ? m.z(rd(word)) : Vector{}, size));
}

/* VFPExpandImm(). */
[[nodiscard]] u64 expand_floating(unsigned imm8, unsigned size) noexcept
{
	const auto shape = floating_bits::format(8U << size);
	const u64 sign = imm8 >> 7U;
	const bool low = (imm8 & 0x40U) != 0U;
	const unsigned repeated = shape.exponent_bits - 3U;
	const u64 exponent = (low ? 0U : u64{1} << (shape.exponent_bits - 1U)) |
		(low ? mask(repeated) << 2 : 0U) | ((imm8 >> 4U) & 3U);
	return (sign << (shape.width - 1U)) |
		(exponent << shape.fraction_bits) |
		(static_cast<u64>(imm8 & 15U) << (shape.fraction_bits - 4U));
}
void duplicate_floating(Machine &m, u32 word) noexcept
{
	const unsigned size = size_of(word);
	m.set_z(rd(word), replicate(expand_floating(bits(word, 5, 8), size),
		size));
}
void copy_floating(Machine &m, u32 word) noexcept
{
	const unsigned size = size_of(word);
	m.set_z(rd(word), select(m.p(bits(word, 16, 4)),
		replicate(expand_floating(bits(word, 5, 8), size), size),
		m.z(rd(word)), size));
}

/* DecodeBitMasks() of the 13-bit N:immr:imms field, or nothing for a
 * reserved value. */
[[nodiscard]] constexpr std::optional<u64> logical_immediate(
	unsigned field) noexcept
{
	const unsigned imms = field & 63U;
	const unsigned immr = (field >> 6U) & 63U;
	const unsigned key = ((field >> 12U) << 6U) | (~imms & 63U);
	if (key < 2U)
		return std::nullopt;
	const unsigned w = 1U
		<< (static_cast<unsigned>(std::bit_width(key)) - 1U);
	const unsigned levels = w - 1U;
	if ((imms & levels) == levels)
		return std::nullopt;
	const unsigned rotation = immr & levels;
	u64 element = mask((imms & levels) + 1U);
	if (rotation != 0U)
		element = ((element >> rotation) |
			(element << (w - rotation))) & mask(w);
	for (unsigned filled = w; filled < 64U; filled *= 2U)
		element |= element << filled;
	return element;
}
[[nodiscard]] constexpr bool has_logical_immediate(u32 word) noexcept
{
	return logical_immediate(bits(word, 5, 13)).has_value();
}
template<Binary operation>
void bitwise_immediate(Machine &m, u32 word) noexcept
{
	m.set_z(rd(word), map<operation>(m.z(rd(word)),
		replicate(logical_immediate(bits(word, 5, 13)).value_or(0), 3),
		3));
}
void duplicate_mask(Machine &m, u32 word) noexcept
{
	m.set_z(rd(word),
		replicate(logical_immediate(bits(word, 5, 13)).value_or(0), 3));
}

/* The index forms: bit 10 makes the base and bit 11 the step a register. */
void index(Machine &m, u32 word) noexcept
{
	const unsigned size = size_of(word);
	const u64 base = bit(word, 10) ? m.x(rn(word)) :
		static_cast<u64>(sx(rn(word), 5));
	const u64 step = bit(word, 11) ? m.x(rm(word)) :
		static_cast<u64>(sx(rm(word), 5));
	Vector result;
	for (unsigned e = 0; e < (vector_size >> size); ++e)
		result.set_element(e, size, base + e * step);
	m.set_z(rd(word), result);
}

/* ADR: Zn plus Zm shifted, with bits 23:22 the element and the extension. */
void vector_address(Machine &m, u32 word) noexcept
{
	const unsigned op = size_of(word);
	const unsigned size = op == 2U ? 2U : 3U;
	const unsigned shift = bits(word, 10, 2);
	const Vector n = m.z(rn(word));
	const Vector o = m.z(rm(word));
	Vector result;
	for (unsigned e = 0; e < (vector_size >> size); ++e) {
		u64 offset = o.element(e, size);
		if (op == 0U)
			offset = static_cast<u64>(sx(offset, 32));
		else if (op == 1U)
			offset &= mask(32);
		result.set_element(e, size,
			n.element(e, size) + (offset << shift));
	}
	m.set_z(rd(word), result);
}

/* The elements of `size` that the pattern in bits 9:5 names, times the
 * multiplier in bits 19:16. */
[[nodiscard]] u64 pattern_count(u32 word) noexcept
{
	return static_cast<u64>(predicate_pattern_count(bits(word, 5, 5),
		vector_size >> size_of(word))) * (bits(word, 16, 4) + 1U);
}

/* Bits 11 and 10 of a saturating count choose a subtraction and an unsigned
 * limit. */
[[nodiscard]] u64 saturating_count(u64 value, u64 count, bool subtract,
	bool is_unsigned, unsigned w) noexcept
{
	if (is_unsigned)
		return subtract ? integer::uqsub(value, count, w) :
			integer::uqadd(value, count, w);
	const i128 wide = sx(value, w);
	const auto change = static_cast<i128>(count);
	return integer::saturate_signed(
		subtract ? wide - change : wide + change, w);
}
/* A 32-bit scalar saturates as W and is extended to X. */
void count_scalar(Machine &m, unsigned target, u64 count, bool subtract,
	bool is_unsigned, bool wide) noexcept
{
	const unsigned w = wide ? 64U : 32U;
	const u64 value = saturating_count(m.x(target) & mask(w), count,
		subtract, is_unsigned, w);
	m.set_x(target, is_unsigned ? value : static_cast<u64>(sx(value, w)));
}
void count_vector(Machine &m, unsigned target, u64 count, bool subtract,
	bool is_unsigned, unsigned size) noexcept
{
	Vector value = m.z(target);
	for (unsigned e = 0; e < (vector_size >> size); ++e)
		value.set_element(e, size, saturating_count(
			value.element(e, size), count, subtract, is_unsigned,
			8U << size));
	m.set_z(target, value);
}

/* SQINC[BHWD], UQINC, SQDEC and UQDEC (scalar) by a pattern's count. */
void saturating_scalar_by_pattern(Machine &m, u32 word) noexcept
{
	count_scalar(m, rd(word), pattern_count(word), bit(word, 11),
		bit(word, 10), bit(word, 20));
}
void saturating_vector_by_pattern(Machine &m, u32 word) noexcept
{
	count_vector(m, rd(word), pattern_count(word), bit(word, 11),
		bit(word, 10), size_of(word));
}
/* INC[HWD] and DEC (vector). */
void vector_by_pattern(Machine &m, u32 word) noexcept
{
	const unsigned size = size_of(word);
	const u64 count = pattern_count(word);
	m.set_z(rd(word), map<integer::add>(m.z(rd(word)),
		replicate(bit(word, 10) ? u64{0} - count : count, size), size));
}

[[nodiscard]] u64 predicate_count(u32 predicate, unsigned size) noexcept
{
	return static_cast<unsigned>(
		std::popcount(predicate & element_bits(size)));
}
/* The same by the active elements of a predicate, in bits 8:5. */
void saturating_scalar_by_predicate(Machine &m, u32 word) noexcept
{
	count_scalar(m, rd(word),
		predicate_count(m.p(bits(word, 5, 4)), size_of(word)),
		bit(word, 17), bit(word, 16), bit(word, 10));
}
void saturating_vector_by_predicate(Machine &m, u32 word) noexcept
{
	const unsigned size = size_of(word);
	count_vector(m, rd(word), predicate_count(m.p(bits(word, 5, 4)), size),
		bit(word, 17), bit(word, 16), size);
}
void scalar_by_predicate(Machine &m, u32 word) noexcept
{
	const u64 count =
		predicate_count(m.p(bits(word, 5, 4)), size_of(word));
	m.set_x(rd(word), bit(word, 16) ? m.x(rd(word)) - count :
		m.x(rd(word)) + count);
}
void vector_by_predicate(Machine &m, u32 word) noexcept
{
	const unsigned size = size_of(word);
	const u64 count = predicate_count(m.p(bits(word, 5, 4)), size);
	m.set_z(rd(word), map<integer::add>(m.z(rd(word)),
		replicate(bit(word, 16) ? u64{0} - count : count, size), size));
}
/* CNTP. */
void count_active(Machine &m, u32 word) noexcept
{
	m.set_x(rd(word), predicate_count(
		m.p(bits(word, 10, 4)) & m.p(bits(word, 5, 4)), size_of(word)));
}

/* ---- Moves and permutations ---- */

void move_prefix(Machine &m, u32 word) noexcept
{
	m.set_z(rd(word), m.z(rn(word)));
}
/* MOVPRFX (predicated): bit 16 merges. */
void move_prefix_predicated(Machine &m, u32 word) noexcept
{
	m.set_z(rd(word), select(m.p(pg(word)), m.z(rn(word)),
		bit(word, 16) ? m.z(rd(word)) : Vector{}, size_of(word)));
}

[[nodiscard]] u64 general_or_sp(const Machine &m, u32 word) noexcept
{
	return m.cpu.read_register(rn(word), true);
}
void duplicate_general(Machine &m, u32 word) noexcept
{
	m.set_z(rd(word), replicate(general_or_sp(m, word), size_of(word)));
}
void copy_general(Machine &m, u32 word) noexcept
{
	const unsigned size = size_of(word);
	merge(m, word, replicate(general_or_sp(m, word), size), size);
}
void copy_scalar(Machine &m, u32 word) noexcept
{
	const unsigned size = size_of(word);
	merge(m, word, replicate(m.z(rn(word)).element(0, size), size), size);
}

/* DUP (element): imm2:tsz holds the index above the size's lowest bit. */
void duplicate_element(Machine &m, u32 word) noexcept
{
	const unsigned field = (size_of(word) << 5U) | bits(word, 16, 5);
	const auto size = static_cast<unsigned>(std::countr_zero(field));
	const unsigned element = field >> (size + 1U);
	const Vector n = m.z(rn(word));
	if (element >= (vector_size >> size))
		m.set_z(rd(word), {});
	else
		m.set_z(rd(word), size == 4U ? n :
			replicate(n.element(element, size), size));
}

void insert_first(Machine &m, u32 word, u64 value) noexcept
{
	const unsigned size = size_of(word);
	const Vector n = m.z(rd(word));
	Vector result;
	result.set_element(0, size, value);
	for (unsigned e = 1; e < (vector_size >> size); ++e)
		result.set_element(e, size, n.element(e - 1U, size));
	m.set_z(rd(word), result);
}
void insert_general(Machine &m, u32 word) noexcept
{
	insert_first(m, word, m.x(rn(word)));
}
void insert_scalar(Machine &m, u32 word) noexcept
{
	insert_first(m, word, m.z(rn(word)).element(0, size_of(word)));
}

void reverse_vector(Machine &m, u32 word) noexcept
{
	const unsigned size = size_of(word);
	const unsigned count = vector_size >> size;
	const Vector n = m.z(rn(word));
	Vector result;
	for (unsigned e = 0; e < count; ++e)
		result.set_element(e, size, n.element(count - 1U - e, size));
	m.set_z(rd(word), result);
}

/* SUNPKLO, SUNPKHI, UUNPKLO and UUNPKHI. */
void unpack(Machine &m, u32 word) noexcept
{
	const unsigned size = size_of(word);
	const unsigned count = vector_size >> size;
	const unsigned w = 8U << (size - 1U);
	const unsigned first = bit(word, 16) ? count : 0U;
	const Vector n = m.z(rn(word));
	Vector result;
	for (unsigned e = 0; e < count; ++e) {
		const u64 value = n.element(first + e, size - 1U);
		result.set_element(e, size, bit(word, 17) ? value :
			static_cast<u64>(sx(value, w)));
	}
	m.set_z(rd(word), result);
}

/* EXT: 16 bytes of low:high from byte bits 20:16:12:10. */
[[nodiscard]] Vector extract(const Vector &low, const Vector &high,
	u32 word) noexcept
{
	unsigned position = (bits(word, 16, 5) << 3U) | bits(word, 10, 3);
	if (position >= vector_size)
		position = 0;
	Vector result;
	for (unsigned i = 0; i < vector_size; ++i) {
		const unsigned from = position + i;
		result.bytes[i] = from < vector_size ? low.bytes[from] :
			high.bytes[from - vector_size];
	}
	return result;
}
void extract_destructive(Machine &m, u32 word) noexcept
{
	m.set_z(rd(word), extract(m.z(rd(word)), m.z(rn(word)), word));
}
void extract_constructive(Machine &m, u32 word) noexcept
{
	m.set_z(rd(word), extract(m.z(rn(word)), m.z(rn(word) + 1U), word));
}

/* TBL of one or two registers, and TBX, which keeps Zd where the index is
 * out of range. */
template<unsigned registers, bool keep>
void table(Machine &m, u32 word) noexcept
{
	const unsigned size = size_of(word);
	const unsigned count = vector_size >> size;
	const std::array<Vector, 2> source{m.z(rn(word)), m.z(rn(word) + 1U)};
	const Vector indices = m.z(rm(word));
	Vector result = keep ? m.z(rd(word)) : Vector{};
	for (unsigned e = 0; e < count; ++e) {
		const u64 position = indices.element(e, size);
		if (position < static_cast<u64>(count) * registers)
			result.set_element(e, size,
				source[position / count].element(
					static_cast<unsigned>(position % count),
					size));
	}
	m.set_z(rd(word), result);
}

/* ZIP1, ZIP2, UZP1, UZP2, TRN1 and TRN2, numbered 0 to 5: which element of
 * the concatenation n:m becomes element e of `count`. */
[[nodiscard]] constexpr unsigned permuted(unsigned op, unsigned e,
	unsigned count) noexcept
{
	const unsigned second = op & 1U;
	switch (op >> 1U) {
	case 0:
		return e / 2U + (second != 0U ? count / 2U : 0U) +
			((e & 1U) != 0U ? count : 0U);
	case 1:
		return 2U * e + second;
	default:
		return (e & ~1U) + second + ((e & 1U) != 0U ? count : 0U);
	}
}
void permute_vector(Machine &m, u32 word) noexcept
{
	const unsigned size = size_of(word);
	const unsigned count = vector_size >> size;
	const std::array<Vector, 2> source{m.z(rn(word)), m.z(rm(word))};
	Vector result;
	for (unsigned e = 0; e < count; ++e) {
		const unsigned from = permuted(bits(word, 10, 3), e, count);
		result.set_element(e, size,
			source[from / count].element(from % count, size));
	}
	m.set_z(rd(word), result);
}

/* An element of a predicate is 1 << size bits of it. */
[[nodiscard]] constexpr u32 predicate_element(u32 predicate, unsigned element,
	unsigned size) noexcept
{
	return bits(predicate, element << size, 1U << size);
}
void permute_predicate(Machine &m, u32 word) noexcept
{
	const unsigned size = size_of(word);
	const unsigned count = vector_size >> size;
	const u32 n = m.p(bits(word, 5, 4));
	const u32 o = m.p(bits(word, 16, 4));
	u32 result = 0;
	for (unsigned e = 0; e < count; ++e) {
		const unsigned from = permuted(bits(word, 10, 3), e, count);
		result |= predicate_element(from < count ? n : o, from % count,
			size) << (e << size);
	}
	m.set_p(word & 15U, result);
}
void reverse_predicate(Machine &m, u32 word) noexcept
{
	const unsigned size = size_of(word);
	const unsigned count = vector_size >> size;
	const u32 n = m.p(bits(word, 5, 4));
	u32 result = 0;
	for (unsigned e = 0; e < count; ++e)
		result |= predicate_element(n, count - 1U - e, size)
			<< (e << size);
	m.set_p(word & 15U, result);
}
/* PUNPKLO and PUNPKHI. */
void unpack_predicate(Machine &m, u32 word) noexcept
{
	const u32 n = m.p(bits(word, 5, 4)) >> (bit(word, 16) ? 8U : 0U);
	u32 result = 0;
	for (unsigned e = 0; e < 8U; ++e)
		result |= bits(n, e, 1) << (2U * e);
	m.set_p(word & 15U, result);
}

void select_vector(Machine &m, u32 word) noexcept
{
	m.set_z(rd(word), select(m.p(bits(word, 10, 4)), m.z(rn(word)),
		m.z(rm(word)), size_of(word)));
}

void compact(Machine &m, u32 word) noexcept
{
	const unsigned size = size_of(word);
	const u32 governing = m.p(pg(word));
	const Vector n = m.z(rn(word));
	Vector result;
	unsigned next = 0;
	for (unsigned e = 0; e < (vector_size >> size); ++e)
		if (active(governing, e, size))
			result.set_element(next++, size, n.element(e, size));
	m.set_z(rd(word), result);
}

/* SPLICE: the elements of `low` from the first active to the last active
 * one, then those of `high` from its start. */
[[nodiscard]] Vector splice(const Vector &low, const Vector &high,
	u32 governing, unsigned size) noexcept
{
	Vector result;
	unsigned next = 0;
	const int last = last_active(governing, size);
	if (last >= 0) {
		const auto first = static_cast<unsigned>(
			std::countr_zero(governing & element_bits(size))) >> size;
		for (unsigned e = first; e <= static_cast<unsigned>(last); ++e)
			result.set_element(next++, size, low.element(e, size));
	}
	for (unsigned e = 0; next < (vector_size >> size); ++e)
		result.set_element(next++, size, high.element(e, size));
	return result;
}
void splice_destructive(Machine &m, u32 word) noexcept
{
	m.set_z(rd(word), splice(m.z(rd(word)), m.z(rn(word)), m.p(pg(word)),
		size_of(word)));
}
void splice_constructive(Machine &m, u32 word) noexcept
{
	m.set_z(rd(word), splice(m.z(rn(word)), m.z(rn(word) + 1U),
		m.p(pg(word)), size_of(word)));
}

/* The element LASTA (after the last active one, `before` false) and LASTB
 * (the last active one) name; `last` is -1 without an active element. */
[[nodiscard]] unsigned last_element(int last, bool before, unsigned count)
	noexcept
{
	if (before)
		return last < 0 ? count - 1U : static_cast<unsigned>(last);
	const auto next = static_cast<unsigned>(last + 1);
	return next >= count ? 0U : next;
}
[[nodiscard]] u64 extract_last(const Machine &m, u32 word) noexcept
{
	const unsigned size = size_of(word);
	return m.z(rn(word)).element(last_element(
		last_active(m.p(pg(word)), size), bit(word, 16),
		vector_size >> size), size);
}
void last_to_general(Machine &m, u32 word) noexcept
{
	m.set_x(rd(word), extract_last(m, word));
}
void last_to_scalar(Machine &m, u32 word) noexcept
{
	set_scalar(m, rd(word), extract_last(m, word), size_of(word));
}
/* CLASTA and CLASTB: without an active element the destination keeps its
 * value, a scalar one its low element. */
[[nodiscard]] bool none_active(const Machine &m, u32 word) noexcept
{
	return (m.p(pg(word)) & element_bits(size_of(word))) == 0U;
}
void conditional_last_to_vector(Machine &m, u32 word) noexcept
{
	if (!none_active(m, word))
		m.set_z(rd(word),
			replicate(extract_last(m, word), size_of(word)));
}
void conditional_last_to_general(Machine &m, u32 word) noexcept
{
	m.set_x(rd(word), none_active(m, word) ?
		m.x(rd(word)) & mask(8U << size_of(word)) :
		extract_last(m, word));
}
void conditional_last_to_scalar(Machine &m, u32 word) noexcept
{
	const unsigned size = size_of(word);
	set_scalar(m, rd(word), none_active(m, word) ?
		m.z(rd(word)).element(0, size) : extract_last(m, word), size);
}

/* ---- Compares and predicates ---- */

/* What a compare takes its second operand from. */
enum class Operand : u8 { vector, wide, signed_immediate, unsigned_immediate };

/* Bit 4 chooses `alternative`, the other compare of the encoding. */
template<Binary relation, Binary alternative, Operand operand, bool sign>
void compare(Machine &m, u32 word) noexcept
{
	const unsigned size = size_of(word);
	const unsigned w = 8U << size;
	const u32 governing = m.p(pg(word)) & element_bits(size);
	const Vector n = m.z(rn(word));
	const Vector o = m.z(rm(word));
	const auto chosen = bit(word, 4) ? alternative : relation;
	u32 result = 0;
	for (unsigned e = 0; e < (vector_size >> size); ++e) {
		if (!active(governing, e, size))
			continue;
		u64 left = n.element(e, size);
		u64 right = 0;
		unsigned compared = w;
		if constexpr (operand == Operand::vector)
			right = o.element(e, size);
		else if constexpr (operand == Operand::signed_immediate)
			right = static_cast<u64>(sx(bits(word, 16, 5), 5)) &
				mask(w);
		else if constexpr (operand == Operand::unsigned_immediate)
			right = bits(word, 14, 7);
		else {
			right = o.element((e << size) >> 3U, 3);
			compared = 64U;
			if (sign)
				left = static_cast<u64>(sx(left, w));
		}
		if (chosen(left, right, compared) != 0U)
			result |= 1U << (e << size);
	}
	set_flags(m, governing, result, size);
	m.set_p(word & 15U, result);
}

/* MATCH, and NMATCH with bit 4: whether any element of Zm equals Zn's. */
void match(Machine &m, u32 word) noexcept
{
	const unsigned size = size_of(word);
	const unsigned count = vector_size >> size;
	const u32 governing = m.p(pg(word)) & element_bits(size);
	const Vector n = m.z(rn(word));
	const Vector o = m.z(rm(word));
	u32 result = 0;
	for (unsigned e = 0; e < count; ++e) {
		if (!active(governing, e, size))
			continue;
		bool found = false;
		for (unsigned i = 0; i < count; ++i)
			found |= n.element(e, size) == o.element(i, size);
		if (found != bit(word, 4))
			result |= 1U << (e << size);
	}
	set_flags(m, governing, result, size);
	m.set_p(word & 15U, result);
}

/* The logical operations on predicates, numbered by bits 23, 9 and 4, with
 * the flags bit 22 asks for. */
void predicate_logical(Machine &m, u32 word) noexcept
{
	const u32 governing = m.p(bits(word, 10, 4));
	const u32 n = m.p(bits(word, 5, 4));
	const u32 o = m.p(bits(word, 16, 4));
	u32 result = 0;
	switch ((bits(word, 23, 1) << 2U) | (bits(word, 9, 1) << 1U) |
		bits(word, 4, 1)) {
	case 0: result = n & o; break;
	case 1: result = n & ~o; break;
	case 2: result = n ^ o; break;
	case 3: /* SEL, which has no flag-setting form. */
		m.set_p(word & 15U, (n & governing) | (o & ~governing));
		return;
	case 4: result = n | o; break;
	case 5: result = n | ~o; break;
	case 6: result = ~(n | o); break;
	default: result = ~(n & o); break;
	}
	result &= governing;
	if (bit(word, 22))
		set_flags(m, governing, result, 0);
	m.set_p(word & 15U, result);
}
[[nodiscard]] constexpr bool not_flag_setting_select(u32 word) noexcept
{
	return (word & 0x00c0'0210U) != 0x0040'0210U;
}

/* The elements before the first true one of `n` (BRKB), and that one too
 * (BRKA), among the active. */
[[nodiscard]] constexpr u32 before_break(u32 governing, u32 n, bool after)
	noexcept
{
	const u32 found = governing & n;
	if (found == 0U)
		return governing;
	const u32 first = found & (~found + 1U);
	return governing & ((first - 1U) | (after ? first : 0U));
}
/* BRKA and BRKB: bit 23 chooses, bit 22 sets the flags, bit 4 merges. */
void break_predicate(Machine &m, u32 word) noexcept
{
	const u32 governing = m.p(bits(word, 10, 4));
	u32 result = before_break(governing, m.p(bits(word, 5, 4)),
		!bit(word, 23));
	if (bit(word, 4))
		result |= m.p(word & 15U) & ~governing;
	if (bit(word, 22))
		set_flags(m, governing, result, 0);
	m.set_p(word & 15U, result);
}
[[nodiscard]] constexpr bool not_flag_setting_merge(u32 word) noexcept
{
	return !bit(word, 22) || !bit(word, 4);
}
[[nodiscard]] bool last_is_active(u32 governing, u32 n) noexcept
{
	const int last = last_active(governing, 0);
	return last >= 0 && ((n >> last) & 1U) != 0U;
}
/* BRKPA, and BRKPB with bit 4. */
void break_pair(Machine &m, u32 word) noexcept
{
	const u32 governing = m.p(bits(word, 10, 4));
	const u32 result = last_is_active(governing, m.p(bits(word, 5, 4))) ?
		before_break(governing, m.p(bits(word, 16, 4)), !bit(word, 4)) :
		0U;
	if (bit(word, 22))
		set_flags(m, governing, result, 0);
	m.set_p(word & 15U, result);
}
void break_next(Machine &m, u32 word) noexcept
{
	const u32 result = last_is_active(m.p(bits(word, 10, 4)),
		m.p(bits(word, 5, 4))) ? m.p(word & 15U) : 0U;
	if (bit(word, 22))
		set_flags(m, all_lanes, result, 0);
	m.set_p(word & 15U, result);
}

void test_predicate(Machine &m, u32 word) noexcept
{
	set_flags(m, m.p(bits(word, 10, 4)), m.p(bits(word, 5, 4)), 0);
}
/* PFIRST: the governing predicate is in bits 8:5. */
void first_predicate(Machine &m, u32 word) noexcept
{
	const u32 governing = m.p(bits(word, 5, 4));
	const u32 result =
		m.p(word & 15U) | (governing & (~governing + 1U));
	set_flags(m, governing, result, 0);
	m.set_p(word & 15U, result);
}
void next_predicate(Machine &m, u32 word) noexcept
{
	const unsigned size = size_of(word);
	const u32 governing = m.p(bits(word, 5, 4)) & element_bits(size);
	auto next = static_cast<unsigned>(
		last_active(m.p(word & 15U), size) + 1);
	while (next < (vector_size >> size) && !active(governing, next, size))
		++next;
	const u32 result =
		next < (vector_size >> size) ? 1U << (next << size) : 0U;
	set_flags(m, governing, result, size);
	m.set_p(word & 15U, result);
}

/* PTRUE, and PTRUES with bit 16. */
void true_predicate(Machine &m, u32 word) noexcept
{
	const unsigned size = size_of(word);
	const unsigned count = predicate_pattern_count(bits(word, 5, 5),
		vector_size >> size);
	const auto result = static_cast<u32>(
		mask(count << size) & element_bits(size));
	if (bit(word, 16))
		set_flags(m, result, result, size);
	m.set_p(word & 15U, result);
}
void false_predicate(Machine &m, u32 word) noexcept
{
	m.set_p(word & 15U, 0);
}

/* The WHILE family: bit 12 compares X, bit 11 unsigned; bit 10 counts up and
 * compares below, else down and above; bit 4 is LE or GT rather than LT or
 * GE. */
void while_compare(Machine &m, u32 word) noexcept
{
	const unsigned size = size_of(word);
	const unsigned count = vector_size >> size;
	const unsigned w = bit(word, 12) ? 64U : 32U;
	const bool up = bit(word, 10);
	const bool inclusive = bit(word, 4) == up;
	const u64 limit = m.x(rm(word)) & mask(w);
	u64 value = m.x(rn(word)) & mask(w);
	u32 result = 0;
	for (unsigned i = 0; i < count; ++i) {
		const u64 low = up ? value : limit;
		const u64 high = up ? limit : value;
		const bool below = bit(word, 11) ? low < high :
			sx(low, w) < sx(high, w);
		if (!below && !(inclusive && low == high))
			break;
		result |= 1U << ((up ? i : count - 1U - i) << size);
		value = (up ? value + 1U : value - 1U) & mask(w);
	}
	set_flags(m, all_lanes, result, size);
	m.set_p(word & 15U, result);
}

/* WHILEWR, and WHILERW with bit 4: the elements before two accesses at Xn
 * and Xm would overlap. */
void while_disjoint(Machine &m, u32 word) noexcept
{
	const unsigned size = size_of(word);
	const u64 n = m.x(rn(word));
	const u64 o = m.x(rm(word));
	const bool either = bit(word, 4);
	const u64 distance =
		(o >= n ? o - n : either ? n - o : u64{0}) >> size;
	const unsigned count = distance == 0U ? vector_size >> size :
		static_cast<unsigned>(
			std::min<u64>(distance, vector_size >> size));
	const auto result = static_cast<u32>(
		mask(count << size) & element_bits(size));
	set_flags(m, all_lanes, result, size);
	m.set_p(word & 15U, result);
}

/* CTERMEQ, and CTERMNE with bit 4: N and V follow, Z and C stay. */
void compare_terminate(Machine &m, u32 word) noexcept
{
	const u64 kept = mask(bit(word, 22) ? 64U : 32U);
	const bool equal = (m.x(rn(word)) & kept) == (m.x(rm(word)) & kept);
	u32 &nzcv = m.cpu.nzcv;
	const bool carry = (nzcv & (1U << 29)) != 0U;
	nzcv &= ~((1U << 31) | (1U << 28));
	if (equal != bit(word, 4))
		nzcv |= 1U << 31;
	else if (!carry)
		nzcv |= 1U << 28;
}

/* ---- SVE2: widening, narrowing, products ---- */

/* How a widening word takes narrow elements: of the bottom or the top half
 * of each wide one, as bit 10 says, or as it always does. */
enum class Half : u8 { selected, bottom, top };

[[nodiscard]] constexpr unsigned half_of(u32 word, Half half) noexcept
{
	return half == Half::selected ? bits(word, 10, 1) :
		half == Half::top ? 1U : 0U;
}

/* Zd (which the operation may read) = op(Zd, narrow Zn, narrow Zm). */
template<Ternary operation>
[[nodiscard]] Vector widen(const Vector &d, const Vector &n, const Vector &o,
	unsigned size, unsigned half_n, unsigned half_o) noexcept
{
	Vector result;
	for (unsigned e = 0; e < (vector_size >> size); ++e)
		result.set_element(e, size, operation(d.element(e, size),
			n.element(2U * e + half_n, size - 1U),
			o.element(2U * e + half_o, size - 1U), 8U << size));
	return result;
}
/* A binary operation where a ternary one is expected. */
template<Binary operation>
constexpr u64 plain(u64, u64 n, u64 m, unsigned w) noexcept
{
	return operation(n, m, w);
}
template<Ternary operation, Half half_n = Half::selected,
	Half half_o = Half::selected>
void widening(Machine &m, u32 word) noexcept
{
	m.set_z(rd(word), widen<operation>(m.z(rd(word)), m.z(rn(word)),
		m.z(rm(word)), size_of(word), half_of(word, half_n),
		half_of(word, half_o)));
}
/* By element: the index is imm:bit 11, over halfwords or words. */
template<Ternary operation>
void widening_indexed(Machine &m, u32 word) noexcept
{
	const unsigned size = size_of(word);
	const Vector o = size == 2U ?
		replicate(m.z(bits(word, 16, 3)).element(
			(bits(word, 19, 2) << 1U) | bits(word, 11, 1), 1), 1) :
		replicate(m.z(bits(word, 16, 4)).element(
			(bits(word, 20, 1) << 1U) | bits(word, 11, 1), 2), 2);
	const unsigned half = bits(word, 10, 1);
	m.set_z(rd(word), widen<operation>(m.z(rd(word)), m.z(rn(word)), o,
		size, half, half));
}
/* SADDW and the like: Zn is wide already. */
template<Binary operation, bool is_signed>
void widening_second(Machine &m, u32 word) noexcept
{
	const unsigned size = size_of(word);
	const Vector n = m.z(rn(word));
	const Vector o = m.z(rm(word));
	Vector result;
	for (unsigned e = 0; e < (vector_size >> size); ++e)
		result.set_element(e, size, operation(n.element(e, size),
			integer::widen<is_signed>(o.element(
				2U * e + bits(word, 10, 1), size - 1U),
				8U << size), 8U << size));
	m.set_z(rd(word), result);
}
/* SSHLL and USHLL: bit 11 is unsigned, and tsz has two bits. */
void widening_shift(Machine &m, u32 word) noexcept
{
	const auto [narrow, amount] = shift_of<true>(shift_field(word));
	const unsigned size = narrow + 1U;
	const Vector n = m.z(rn(word));
	Vector result;
	for (unsigned e = 0; e < (vector_size >> size); ++e) {
		const u64 value =
			n.element(2U * e + bits(word, 10, 1), narrow);
		result.set_element(e, size, (bit(word, 11) ? value :
			static_cast<u64>(sx(value, 8U << narrow))) << amount);
	}
	m.set_z(rd(word), result);
}
/* SADALP and UADALP: Zda plus the sum of each pair of Zn, merging. */
template<bool is_signed>
void accumulate_pairs(Machine &m, u32 word) noexcept
{
	const unsigned size = size_of(word);
	const unsigned w = 8U << size;
	const Vector d = m.z(rd(word));
	const Vector n = m.z(rn(word));
	Vector result;
	for (unsigned e = 0; e < (vector_size >> size); ++e)
		result.set_element(e, size, d.element(e, size) +
			integer::widen<is_signed>(
				n.element(2U * e, size - 1U), w) +
			integer::widen<is_signed>(
				n.element(2U * e + 1U, size - 1U), w));
	merge(m, word, result, size);
}
/* EORBT and EORTB: narrow halves of one size, the other half kept. */
void interleaved_eor(Machine &m, u32 word) noexcept
{
	const unsigned size = size_of(word);
	const unsigned to = bits(word, 10, 1);
	const Vector n = m.z(rn(word));
	const Vector o = m.z(rm(word));
	Vector result = m.z(rd(word));
	for (unsigned e = 0; e < (vector_size >> size); e += 2U)
		result.set_element(e + to, size, n.element(e + to, size) ^
			o.element(e + 1U - to, size));
	m.set_z(rd(word), result);
}

/* Narrow results go to the bottom halves and clear the top ones, or with
 * bit 10 go to the top halves and keep the bottom ones. */
template<typename Each>
void narrow(Machine &m, u32 word, unsigned size, Each &&value) noexcept
{
	const bool top = bit(word, 10);
	Vector result = top ? m.z(rd(word)) : Vector{};
	for (unsigned e = 0; e < (vector_size >> (size + 1U)); ++e)
		result.set_element(2U * e + (top ? 1U : 0U), size, value(e));
	m.set_z(rd(word), result);
}
/* The saturation of a narrowing word. */
enum class Limit : u8 { none, to_signed, to_unsigned, signed_to_unsigned };

template<Limit limit>
[[nodiscard]] u64 limited(u64 value, i128 shifted, unsigned w) noexcept
{
	if constexpr (limit == Limit::none)
		return value;
	else if constexpr (limit == Limit::to_signed)
		return integer::saturate_signed(shifted, w);
	else
		return integer::saturate_unsigned(shifted, w);
}
template<Limit limit, bool rounding>
void narrowing_shift(Machine &m, u32 word) noexcept
{
	const auto [size, amount] = shift_of<false>(shift_field(word));
	const unsigned w = 8U << size;
	const Vector n = m.z(rn(word));
	narrow(m, word, size, [&, size = size, amount = amount](unsigned e) {
		const u64 source = n.element(e, size + 1U);
		i128 value = limit == Limit::to_unsigned ?
			static_cast<i128>(source) :
			static_cast<i128>(sx(source, 2U * w));
		if (rounding)
			value += static_cast<i128>(1) << (amount - 1U);
		value >>= amount;
		return limited<limit>(static_cast<u64>(value), value, w);
	});
}
/* SQXTN, UQXTN and SQXTUN: tsz has one bit set. */
template<Limit limit>
void narrowing_extract(Machine &m, u32 word) noexcept
{
	const auto size = static_cast<unsigned>(
		std::countr_zero(shift_field(word) >> 3U));
	const Vector n = m.z(rn(word));
	narrow(m, word, size, [&](unsigned e) {
		const u64 source = n.element(e, size + 1U);
		return limited<limit>(source, limit == Limit::to_unsigned ?
			static_cast<i128>(source) :
			static_cast<i128>(sx(source, 16U << size)),
			8U << size);
	});
}
[[nodiscard]] constexpr bool has_narrow_size(u32 word) noexcept
{
	return std::has_single_bit(shift_field(word) >> 3U);
}
/* ADDHN, SUBHN and their rounding forms: the high half of the result. */
template<Binary operation, bool rounding>
void narrowing_high(Machine &m, u32 word) noexcept
{
	const unsigned size = size_of(word) - 1U;
	const unsigned w = 8U << size;
	const Vector n = m.z(rn(word));
	const Vector o = m.z(rm(word));
	narrow(m, word, size, [&](unsigned e) {
		return (operation(n.element(e, size + 1U),
			o.element(e, size + 1U), 2U * w) +
			(rounding ? u64{1} << (w - 1U) : 0U)) >> w;
	});
}

/* ADCLB, ADCLT, SBCLB and SBCLT: bit 23 subtracts, bit 22 is the size. */
void add_carry_long(Machine &m, u32 word) noexcept
{
	const unsigned size = 2U + bits(word, 22, 1);
	const unsigned w = 8U << size;
	const Vector d = m.z(rd(word));
	const Vector n = m.z(rn(word));
	const Vector o = m.z(rm(word));
	Vector result;
	for (unsigned e = 0; e < (vector_size >> size); e += 2U) {
		u64 value = n.element(e + bits(word, 10, 1), size);
		if (bit(word, 23))
			value = ~value & mask(w);
		const u128 sum = static_cast<u128>(d.element(e, size)) + value +
			(o.element(e + 1U, size) & 1U);
		result.set_element(e, size, static_cast<u64>(sum));
		result.set_element(e + 1U, size, static_cast<u64>(sum >> w));
	}
	m.set_z(rd(word), result);
}

/* CADD, and SQCADD with bit 16: Zm rotated by 90 or, with bit 10, 270
 * degrees. */
void complex_add(Machine &m, u32 word) noexcept
{
	const unsigned size = size_of(word);
	const unsigned w = 8U << size;
	const bool saturating = bit(word, 16);
	const Vector n = m.z(rd(word));
	const Vector o = m.z(rn(word));
	Vector result;
	for (unsigned e = 0; e < (vector_size >> size); ++e) {
		const bool subtract = ((e & 1U) == 0U) != bit(word, 10);
		const u64 left = n.element(e, size);
		const u64 right = o.element(e ^ 1U, size);
		result.set_element(e, size, subtract ?
			(saturating ? integer::sqsub(left, right, w) :
				left - right) :
			(saturating ? integer::sqadd(left, right, w) :
				left + right));
	}
	m.set_z(rd(word), result);
}
/* CMLA and SQRDCMLAH. */
template<Ternary plus, Ternary minus>
[[nodiscard]] Vector complex_multiply(const Vector &d, const Vector &n,
	const Vector &o, unsigned size, unsigned rotation) noexcept
{
	const unsigned a = rotation & 1U;
	const unsigned w = 8U << size;
	Vector result;
	for (unsigned e = 0; e < (vector_size >> size); ++e) {
		const bool real = (e & 1U) == 0U;
		const unsigned pair = e & ~1U;
		const bool subtract = real ? rotation == 1U || rotation == 2U :
			rotation >= 2U;
		const u64 left = n.element(pair + a, size);
		const u64 right = o.element(pair + (real ? a : 1U - a), size);
		result.set_element(e, size, subtract ?
			minus(d.element(e, size), left, right, w) :
			plus(d.element(e, size), left, right, w));
	}
	return result;
}
/* The group of elements that a by-element dot or complex product repeats: a
 * word of Zm, or a doubleword with size 3. */
[[nodiscard]] Vector indexed_group(const Machine &m, u32 word) noexcept
{
	return size_of(word) == 2U ?
		replicate(m.z(bits(word, 16, 3)).element(bits(word, 19, 2), 2), 2) :
		replicate(m.z(bits(word, 16, 4)).element(bits(word, 20, 1), 3), 3);
}
template<Ternary plus, Ternary minus>
void complex_multiply_add(Machine &m, u32 word) noexcept
{
	m.set_z(rd(word), complex_multiply<plus, minus>(m.z(rd(word)),
		m.z(rn(word)), m.z(rm(word)), size_of(word),
		bits(word, 10, 2)));
}
template<Ternary plus, Ternary minus>
void complex_multiply_add_indexed(Machine &m, u32 word) noexcept
{
	m.set_z(rd(word), complex_multiply<plus, minus>(m.z(rd(word)),
		m.z(rn(word)), indexed_group(m, word), size_of(word) - 1U,
		bits(word, 10, 2)));
}

/* The dot products of four elements a quarter of the result's size. */
template<bool signed_n, bool signed_o, bool by_element>
void dot(Machine &m, u32 word) noexcept
{
	const unsigned size = size_of(word);
	const unsigned part = size - 2U;
	const Vector d = m.z(rd(word));
	const Vector n = m.z(rn(word));
	const Vector o = by_element ? indexed_group(m, word) : m.z(rm(word));
	Vector result;
	for (unsigned e = 0; e < (vector_size >> size); ++e) {
		u64 sum = d.element(e, size);
		for (unsigned i = 0; i < 4U; ++i) {
			const u64 left = n.element(4U * e + i, part);
			const u64 right = o.element(4U * e + i, part);
			sum += (signed_n ? static_cast<u64>(sx(left, 8U << part)) :
				left) *
				(signed_o ? static_cast<u64>(
						sx(right, 8U << part)) : right);
		}
		result.set_element(e, size, sum);
	}
	m.set_z(rd(word), result);
}
template<bool by_element>
void complex_dot(Machine &m, u32 word) noexcept
{
	const unsigned size = size_of(word);
	const unsigned part = size - 2U;
	const unsigned rotation = bits(word, 10, 2);
	const unsigned a = rotation & 1U;
	const bool subtract = rotation == 0U || rotation == 3U;
	const Vector d = m.z(rd(word));
	const Vector n = m.z(rn(word));
	const Vector o = by_element ? indexed_group(m, word) : m.z(rm(word));
	const auto value = [part](const Vector &source, unsigned e) noexcept {
		return static_cast<u64>(sx(source.element(e, part), 8U << part));
	};
	Vector result;
	for (unsigned e = 0; e < (vector_size >> size); ++e) {
		u64 sum = d.element(e, size);
		for (unsigned i = 4U * e; i < 4U * e + 4U; i += 2U) {
			const u64 real = value(n, i) * value(o, i + a);
			const u64 imaginary =
				value(n, i + 1U) * value(o, i + 1U - a);
			sum += subtract ? real - imaginary : real + imaginary;
		}
		result.set_element(e, size, sum);
	}
	m.set_z(rd(word), result);
}
/* SMMLA, USMMLA and UMMLA: 2x8 by 8x2 matrices of bytes. */
template<bool signed_n, bool signed_o>
void matrix_multiply(Machine &m, u32 word) noexcept
{
	const Vector n = m.z(rn(word));
	const Vector o = m.z(rm(word));
	Vector result = m.z(rd(word));
	for (unsigned e = 0; e < 4U; ++e) {
		u32 sum = result.get<u32>(e);
		for (unsigned i = 0; i < 8U; ++i) {
			const u64 left = n.get<u8>(8U * (e / 2U) + i);
			const u64 right = o.get<u8>(8U * (e % 2U) + i);
			sum += static_cast<u32>((signed_n ?
				static_cast<u64>(sx(left, 8)) : left) *
				(signed_o ? static_cast<u64>(sx(right, 8)) :
					right));
		}
		result.set(e, sum);
	}
	m.set_z(rd(word), result);
}

/* HISTCNT: for each active element, how many active ones up to it Zm has
 * equal to it. */
void histogram_count(Machine &m, u32 word) noexcept
{
	const unsigned size = size_of(word);
	const u32 governing = m.p(pg(word));
	const Vector n = m.z(rn(word));
	const Vector o = m.z(rm(word));
	Vector result;
	for (unsigned e = 0; e < (vector_size >> size); ++e) {
		if (!active(governing, e, size))
			continue;
		u64 count = 0;
		for (unsigned i = 0; i <= e; ++i)
			if (active(governing, i, size) &&
			    n.element(e, size) == o.element(i, size))
				++count;
		result.set_element(e, size, count);
	}
	m.set_z(rd(word), result);
}
void histogram_segment(Machine &m, u32 word) noexcept
{
	const Vector n = m.z(rn(word));
	const Vector o = m.z(rm(word));
	Vector result;
	for (unsigned e = 0; e < vector_size; ++e)
		result.set(e, static_cast<u8>(std::count(o.bytes.begin(),
			o.bytes.end(), n.bytes[e])));
	m.set_z(rd(word), result);
}

/* The prefetches, which access nothing. */
void no_operation(Machine &, u32) noexcept {}

/* ---- The table ---- */

/* The element sizes bits 23:22 may name. */
constexpr u8 any_size = 0b1111;
constexpr u8 from_half = 0b1110;
constexpr u8 from_word = 0b1100;
constexpr u8 only_byte = 0b0001;
constexpr u8 only_double = 0b1000;
constexpr u8 up_to_word = 0b0111;
constexpr u8 up_to_half = 0b0011;

struct Row final {
	u32 mask{};
	u32 value{};
	Handler handler{};
	u8 sizes{any_size};
	bool (*condition)(u32) noexcept {};

	[[nodiscard]] constexpr bool matches(u32 word) const noexcept
	{
		return (word & mask) == value &&
			((sizes >> size_of(word)) & 1U) != 0U &&
			(condition == nullptr || condition(word));
	}
};

/* A scalar index of XZR names another word. */
[[nodiscard]] constexpr bool indexed_by_register(u32 word) noexcept
{
	return rm(word) != 31U;
}
[[nodiscard]] constexpr bool indexed_structure(u32 word) noexcept
{
	return indexed_by_register(word) && bits(word, 21, 2) != 0U;
}
[[nodiscard]] constexpr bool is_structure(u32 word) noexcept
{
	return bits(word, 21, 2) != 0U;
}
/* ST1 never narrows its memory's element. */
[[nodiscard]] constexpr bool store_fits(u32 word) noexcept
{
	return bits(word, 21, 2) >= bits(word, 23, 2);
}
[[nodiscard]] constexpr bool indexed_store_fits(u32 word) noexcept
{
	return store_fits(word) && indexed_by_register(word);
}
/* The memory sizes (bits 24:23) and extensions (bit 14) of the gathers and
 * scatters: a load that extends nothing is the unsigned one, a scaled offset
 * is not of bytes, and a word element holds no doubleword. */
template<unsigned element, bool scaled, unsigned unsigned_bit>
[[nodiscard]] constexpr bool gathers(u32 word) noexcept
{
	const unsigned memory = bits(word, 23, 2);
	return memory <= element && (memory != element || bit(word, unsigned_bit)) &&
		(!scaled || memory != 0U);
}
template<unsigned element, bool scaled>
[[nodiscard]] constexpr bool scatters(u32 word) noexcept
{
	const unsigned memory = bits(word, 23, 2);
	return memory <= element && (!scaled || memory != 0U);
}
[[nodiscard]] constexpr bool has_element_size(u32 word) noexcept
{
	return bits(word, 16, 5) != 0U;
}

template<Binary operation, bool is_signed>
constexpr Ternary widened = plain<integer::widened<operation, is_signed>>;
template<Binary operation, bool is_signed>
constexpr Ternary accumulated =
	integer::accumulate<integer::widened<operation, is_signed>>;
template<bool is_signed, bool rounding, bool saturating>
constexpr Binary by_element =
	integer::shift_by_element<is_signed, rounding, saturating>;

using namespace sm0::integer;
using fp::Constant;
using fp::Identity;
using fp::Relation;

// clang-format off
constexpr Row rows[] = {
	/* 0x04: predicated integer arithmetic (Zdn, Pg/M, Zm). */
	{0xff3fe000, 0x04000000, predicated<add>},
	{0xff3fe000, 0x04010000, predicated<sub>},
	{0xff3fe000, 0x04030000, predicated<reversed<sub>>},
	{0xff3fe000, 0x04080000, predicated<smax>},
	{0xff3fe000, 0x04090000, predicated<umax>},
	{0xff3fe000, 0x040a0000, predicated<smin>},
	{0xff3fe000, 0x040b0000, predicated<umin>},
	{0xff3fe000, 0x040c0000, predicated<sabd>},
	{0xff3fe000, 0x040d0000, predicated<uabd>},
	{0xff3fe000, 0x04100000, predicated<mul>},
	{0xff3fe000, 0x04120000, predicated<smulh>},
	{0xff3fe000, 0x04130000, predicated<umulh>},
	{0xff3fe000, 0x04140000, predicated<sdiv>, from_word},
	{0xff3fe000, 0x04150000, predicated<udiv>, from_word},
	{0xff3fe000, 0x04160000, predicated<reversed<sdiv>>, from_word},
	{0xff3fe000, 0x04170000, predicated<reversed<udiv>>, from_word},
	{0xff3fe000, 0x04180000, predicated<orr>},
	{0xff3fe000, 0x04190000, predicated<eor>},
	{0xff3fe000, 0x041a0000, predicated<and_>},
	{0xff3fe000, 0x041b0000, predicated<bic>},
	/* Reductions, and MOVPRFX (predicated). */
	{0xff3fe000, 0x04002000, reduce_add<true>, up_to_word},
	{0xff3fe000, 0x04012000, reduce_add<false>},
	{0xff3fe000, 0x04082000, reduce<smax, Neutral::least_signed>},
	{0xff3fe000, 0x04092000, reduce<umax, Neutral::zero>},
	{0xff3fe000, 0x040a2000, reduce<smin, Neutral::greatest_signed>},
	{0xff3fe000, 0x040b2000, reduce<umin, Neutral::ones>},
	{0xff3ee000, 0x04102000, move_prefix_predicated},
	{0xff3fe000, 0x04182000, reduce<orr, Neutral::zero>},
	{0xff3fe000, 0x04192000, reduce<eor, Neutral::zero>},
	{0xff3fe000, 0x041a2000, reduce<and_, Neutral::ones>},
	/* MLA, MLS, MAD and MSB. */
	{0xff20e000, 0x04004000, predicated_accumulate<mla>},
	{0xff20e000, 0x04006000, predicated_accumulate<mls>},
	{0xff20e000, 0x0400c000, predicated_multiply_add<mla>},
	{0xff20e000, 0x0400e000, predicated_multiply_add<mls>},
	/* Predicated shifts: immediate, by vector, by doubleword. */
	{0xff3fe000, 0x04008000, predicated_shift<asr, false>, any_size, has_predicated_shift},
	{0xff3fe000, 0x04018000, predicated_shift<lsr, false>, any_size, has_predicated_shift},
	{0xff3fe000, 0x04038000, predicated_shift<lsl, true>, any_size, has_predicated_shift},
	{0xff3fe000, 0x04048000, predicated_shift<asrd, false>, any_size, has_predicated_shift},
	{0xff3fe000, 0x04068000, predicated_shift<sqshl, true>, any_size, has_predicated_shift},
	{0xff3fe000, 0x04078000, predicated_shift<uqshl, true>, any_size, has_predicated_shift},
	{0xff3fe000, 0x040c8000, predicated_shift<srshr, false>, any_size, has_predicated_shift},
	{0xff3fe000, 0x040d8000, predicated_shift<urshr, false>, any_size, has_predicated_shift},
	{0xff3fe000, 0x040f8000, predicated_shift<sqshlu, true>, any_size, has_predicated_shift},
	{0xff3fe000, 0x04108000, predicated<asr>},
	{0xff3fe000, 0x04118000, predicated<lsr>},
	{0xff3fe000, 0x04138000, predicated<lsl>},
	{0xff3fe000, 0x04148000, predicated<reversed<asr>>},
	{0xff3fe000, 0x04158000, predicated<reversed<lsr>>},
	{0xff3fe000, 0x04178000, predicated<reversed<lsl>>},
	{0xff3fe000, 0x04188000, predicated_wide_shift<asr>, up_to_word},
	{0xff3fe000, 0x04198000, predicated_wide_shift<lsr>, up_to_word},
	{0xff3fe000, 0x041b8000, predicated_wide_shift<lsl>, up_to_word},
	/* Predicated unary operations. */
	{0xff3fe000, 0x0410a000, predicated_unary<sign_extend<8>>, from_half},
	{0xff3fe000, 0x0411a000, predicated_unary<zero_extend<8>>, from_half},
	{0xff3fe000, 0x0412a000, predicated_unary<sign_extend<16>>, from_word},
	{0xff3fe000, 0x0413a000, predicated_unary<zero_extend<16>>, from_word},
	{0xff3fe000, 0x0414a000, predicated_unary<sign_extend<32>>, only_double},
	{0xff3fe000, 0x0415a000, predicated_unary<zero_extend<32>>, only_double},
	{0xff3fe000, 0x0416a000, predicated_unary<integer::abs>},
	{0xff3fe000, 0x0417a000, predicated_unary<neg>},
	{0xff3fe000, 0x0418a000, predicated_unary<cls>},
	{0xff3fe000, 0x0419a000, predicated_unary<clz>},
	{0xff3fe000, 0x041aa000, predicated_unary<cnt>},
	{0xff3fe000, 0x041ba000, predicated_unary<cnot>},
	{0xff3fe000, 0x041ca000, predicated_unary<integer::fabs>, from_half},
	{0xff3fe000, 0x041da000, predicated_unary<fneg>, from_half},
	{0xff3fe000, 0x041ea000, predicated_unary<not_>},
	/* Unpredicated arithmetic and logic. */
	{0xff20fc00, 0x04200000, unpredicated<add>},
	{0xff20fc00, 0x04200400, unpredicated<sub>},
	{0xff20fc00, 0x04201000, unpredicated<sqadd>},
	{0xff20fc00, 0x04201400, unpredicated<uqadd>},
	{0xff20fc00, 0x04201800, unpredicated<sqsub>},
	{0xff20fc00, 0x04201c00, unpredicated<uqsub>},
	{0xffe0fc00, 0x04203000, bitwise<and_>},
	{0xffe0fc00, 0x04603000, bitwise<orr>},
	{0xffe0fc00, 0x04a03000, bitwise<eor>},
	{0xffe0fc00, 0x04e03000, bitwise<bic>},
	{0xff20fc00, 0x04203400, exclusive_or_rotate, any_size, has_shift},
	{0xffe0fc00, 0x04203800, bitwise_ternary<eor3>},
	{0xffe0fc00, 0x04603800, bitwise_ternary<bcax>},
	{0xffe0fc00, 0x04203c00, bitwise_ternary<bsl>},
	{0xffe0fc00, 0x04603c00, bitwise_ternary<bsl1n>},
	{0xffe0fc00, 0x04a03c00, bitwise_ternary<bsl2n>},
	{0xffe0fc00, 0x04e03c00, bitwise_ternary<nbsl>},
	{0xff20f000, 0x04204000, index},
	{0xff20fc00, 0x04206000, unpredicated<mul>},
	{0xff20fc00, 0x04206400, unpredicated<pmul>, only_byte},
	{0xff20fc00, 0x04206800, unpredicated<smulh>},
	{0xff20fc00, 0x04206c00, unpredicated<umulh>},
	{0xff20fc00, 0x04207000, unpredicated<sqdmulh>},
	{0xff20fc00, 0x04207400, unpredicated<sqrdmulh>},
	{0xff20fc00, 0x04208000, unpredicated_wide_shift<asr>, up_to_word},
	{0xff20fc00, 0x04208400, unpredicated_wide_shift<lsr>, up_to_word},
	{0xff20fc00, 0x04208c00, unpredicated_wide_shift<lsl>, up_to_word},
	{0xff20fc00, 0x04209000, unpredicated_shift<asr, false>, any_size, has_shift},
	{0xff20fc00, 0x04209400, unpredicated_shift<lsr, false>, any_size, has_shift},
	{0xff20fc00, 0x04209c00, unpredicated_shift<lsl, true>, any_size, has_shift},
	{0xff20f000, 0x0420a000, vector_address},
	{0xfffffc00, 0x0420bc00, move_prefix},
	/* Counts; the scalar CNT, INC and DEC are of the vector-length family. */
	{0xff30f000, 0x0420c000, saturating_vector_by_pattern, from_half},
	{0xff30f800, 0x0430c000, vector_by_pattern, from_half},
	{0xff20f000, 0x0420f000, saturating_scalar_by_pattern},

	/* 0x05: immediates, permutations and moves. */
	{0xfffc0000, 0x05000000, bitwise_immediate<orr>, any_size, has_logical_immediate},
	{0xfffc0000, 0x05400000, bitwise_immediate<eor>, any_size, has_logical_immediate},
	{0xfffc0000, 0x05800000, bitwise_immediate<and_>, any_size, has_logical_immediate},
	{0xfffc0000, 0x05c00000, duplicate_mask, any_size, has_logical_immediate},
	{0xff308000, 0x05100000, copy_immediate, any_size, immediate_fits},
	{0xff30e000, 0x0510c000, copy_floating, from_half},
	{0xffe0e000, 0x05200000, extract_destructive},
	{0xffe0e000, 0x05600000, extract_constructive},
	{0xff20fc00, 0x05202000, duplicate_element, any_size, has_element_size},
	{0xff20fc00, 0x05202800, table<2, false>},
	{0xff20fc00, 0x05202c00, table<1, true>},
	{0xff20fc00, 0x05203000, table<1, false>},
	{0xff3ffc00, 0x05203800, duplicate_general},
	{0xff3ffc00, 0x05243800, insert_general},
	{0xff3cfc00, 0x05303800, unpack, from_half},
	{0xff3ffc00, 0x05343800, insert_scalar},
	{0xff3ffc00, 0x05383800, reverse_vector},
	{0xff30fa10, 0x05204000, permute_predicate},
	{0xff30fa10, 0x05204800, permute_predicate},
	{0xff30fa10, 0x05205000, permute_predicate},
	{0xfffefe10, 0x05304000, unpack_predicate},
	{0xff3ffe10, 0x05344000, reverse_predicate},
	{0xff20f800, 0x05206000, permute_vector},
	{0xff20f800, 0x05206800, permute_vector},
	{0xff20f800, 0x05207000, permute_vector},
	{0xff3fe000, 0x05208000, copy_scalar},
	{0xff3fe000, 0x05218000, compact, from_word},
	{0xff3ee000, 0x05228000, last_to_scalar},
	{0xff3fe000, 0x05248000, predicated_unary<reverse<8>>, from_half},
	{0xff3fe000, 0x05258000, predicated_unary<reverse<16>>, from_word},
	{0xff3fe000, 0x05268000, predicated_unary<reverse<32>>, only_double},
	{0xff3fe000, 0x05278000, predicated_unary<reverse<1>>},
	{0xff3ee000, 0x05288000, conditional_last_to_vector},
	{0xff3ee000, 0x052a8000, conditional_last_to_scalar},
	{0xff3fe000, 0x052c8000, splice_destructive},
	{0xff3fe000, 0x052d8000, splice_constructive},
	{0xff3ee000, 0x0520a000, last_to_general},
	{0xff3fe000, 0x0528a000, copy_general},
	{0xff3ee000, 0x0530a000, conditional_last_to_general},
	{0xff20c000, 0x0520c000, select_vector},

	/* 0x24 and 0x25: compares, and what works on predicates. */
	{0xff20e000, 0x24000000, compare<hs, hi, Operand::vector, false>},
	{0xff20e000, 0x24002000, compare<eq, ne, Operand::wide, true>, up_to_word},
	{0xff20e000, 0x24004000, compare<ge, gt, Operand::wide, true>, up_to_word},
	{0xff20e000, 0x24006000, compare<lt, le, Operand::wide, true>, up_to_word},
	{0xff20e000, 0x24008000, compare<ge, gt, Operand::vector, true>},
	{0xff20e000, 0x2400a000, compare<eq, ne, Operand::vector, true>},
	{0xff20e000, 0x2400c000, compare<hs, hi, Operand::wide, false>, up_to_word},
	{0xff20e000, 0x2400e000, compare<lo, ls, Operand::wide, false>, up_to_word},
	{0xff202000, 0x24200000, compare<hs, hi, Operand::unsigned_immediate, false>},
	{0xff202000, 0x24202000, compare<lo, ls, Operand::unsigned_immediate, false>},
	{0xff20e000, 0x25000000, compare<ge, gt, Operand::signed_immediate, true>},
	{0xff20e000, 0x25002000, compare<lt, le, Operand::signed_immediate, true>},
	{0xff20e000, 0x25008000, compare<eq, ne, Operand::signed_immediate, true>},
	{0xff30c000, 0x25004000, predicate_logical, any_size, not_flag_setting_select},
	{0xffb0c200, 0x2500c000, break_pair},
	{0xff3fc200, 0x25104000, break_predicate, any_size, not_flag_setting_merge},
	{0xffbfc210, 0x25184000, break_next},
	{0xffffc21f, 0x2550c000, test_predicate},
	{0xfffffe10, 0x2558c000, first_predicate},
	{0xff3ffe10, 0x2519c400, next_predicate},
	{0xff3efc10, 0x2518e000, true_predicate},
	{0xfffffff0, 0x2518e400, false_predicate},
	{0xff3fc200, 0x25208000, count_active},
	{0xff3cfe00, 0x25288000, saturating_vector_by_predicate, from_half},
	{0xff3cfa00, 0x25288800, saturating_scalar_by_predicate},
	{0xff3efe00, 0x252c8000, vector_by_predicate, from_half},
	{0xff3efe00, 0x252c8800, scalar_by_predicate},
	{0xff20e000, 0x25200000, while_compare},
	{0xff20fc00, 0x25203000, while_disjoint},
	{0xffa0fc0f, 0x25a02000, compare_terminate},
	{0xff3fc000, 0x2520c000, arithmetic_immediate<add>, any_size, immediate_fits},
	{0xff3fc000, 0x2521c000, arithmetic_immediate<sub>, any_size, immediate_fits},
	{0xff3fc000, 0x2523c000, arithmetic_immediate<reversed<sub>>, any_size, immediate_fits},
	{0xff3fc000, 0x2524c000, arithmetic_immediate<suqadd>, any_size, immediate_fits},
	{0xff3fc000, 0x2525c000, arithmetic_immediate<uqadd>, any_size, immediate_fits},
	{0xff3fc000, 0x2526c000, arithmetic_immediate<sqsub_unsigned>, any_size, immediate_fits},
	{0xff3fc000, 0x2527c000, arithmetic_immediate<uqsub>, any_size, immediate_fits},
	{0xff3fe000, 0x2528c000, small_immediate<smax, true>},
	{0xff3fe000, 0x2529c000, small_immediate<umax, false>},
	{0xff3fe000, 0x252ac000, small_immediate<smin, true>},
	{0xff3fe000, 0x252bc000, small_immediate<umin, false>},
	{0xff3fe000, 0x2530c000, small_immediate<mul, true>},
	{0xff3fc000, 0x2538c000, duplicate_immediate, any_size, immediate_fits},
	{0xff3fe000, 0x2539c000, duplicate_floating, from_half},

	/* 0x44: SVE2 products and predicated arithmetic. */
	{0xff20fc00, 0x44000000, dot<true, true, false>, from_word},
	{0xff20fc00, 0x44000400, dot<false, false, false>, from_word},
	{0xff20fc00, 0x44000800, widening<sqdmlal<false>, Half::bottom, Half::top>, from_half},
	{0xff20fc00, 0x44000c00, widening<sqdmlal<true>, Half::bottom, Half::top>, from_half},
	{0xff20f000, 0x44001000, complex_dot<false>, from_word},
	{0xff20f000, 0x44002000, complex_multiply_add<mla, mls>},
	{0xff20f000, 0x44003000, complex_multiply_add<sqrdmla<false>, sqrdmla<true>>},
	{0xff20f800, 0x44004000, widening<mlal<true>>, from_half},
	{0xff20f800, 0x44004800, widening<mlal<false>>, from_half},
	{0xff20f800, 0x44005000, widening<mlsl<true>>, from_half},
	{0xff20f800, 0x44005800, widening<mlsl<false>>, from_half},
	{0xff20f800, 0x44006000, widening<sqdmlal<false>>, from_half},
	{0xff20f800, 0x44006800, widening<sqdmlal<true>>, from_half},
	{0xff20fc00, 0x44007000, unpredicated_accumulate<sqrdmla<false>>},
	{0xff20fc00, 0x44007400, unpredicated_accumulate<sqrdmla<true>>},
	{0xffe0fc00, 0x44807800, dot<false, true, false>},
	{0xff3fe000, 0x44028000, predicated<by_element<true, true, false>>},
	{0xff3fe000, 0x44038000, predicated<by_element<false, true, false>>},
	{0xff3fe000, 0x44068000, predicated<reversed<by_element<true, true, false>>>},
	{0xff3fe000, 0x44078000, predicated<reversed<by_element<false, true, false>>>},
	{0xff3fe000, 0x44088000, predicated<by_element<true, false, true>>},
	{0xff3fe000, 0x44098000, predicated<by_element<false, false, true>>},
	{0xff3fe000, 0x440a8000, predicated<by_element<true, true, true>>},
	{0xff3fe000, 0x440b8000, predicated<by_element<false, true, true>>},
	{0xff3fe000, 0x440c8000, predicated<reversed<by_element<true, false, true>>>},
	{0xff3fe000, 0x440d8000, predicated<reversed<by_element<false, false, true>>>},
	{0xff3fe000, 0x440e8000, predicated<reversed<by_element<true, true, true>>>},
	{0xff3fe000, 0x440f8000, predicated<reversed<by_element<false, true, true>>>},
	{0xff3fe000, 0x44108000, predicated<halving<true, false, false>>},
	{0xff3fe000, 0x44118000, predicated<halving<false, false, false>>},
	{0xff3fe000, 0x44128000, predicated<halving<true, true, false>>},
	{0xff3fe000, 0x44138000, predicated<halving<false, true, false>>},
	{0xff3fe000, 0x44148000, predicated<halving<true, false, true>>},
	{0xff3fe000, 0x44158000, predicated<halving<false, false, true>>},
	{0xff3fe000, 0x44168000, predicated<reversed<halving<true, true, false>>>},
	{0xff3fe000, 0x44178000, predicated<reversed<halving<false, true, false>>>},
	{0xff3fe000, 0x44188000, predicated<sqadd>},
	{0xff3fe000, 0x44198000, predicated<uqadd>},
	{0xff3fe000, 0x441a8000, predicated<sqsub>},
	{0xff3fe000, 0x441b8000, predicated<uqsub>},
	{0xff3fe000, 0x441c8000, predicated<suqadd>},
	{0xff3fe000, 0x441d8000, predicated<usqadd>},
	{0xff3fe000, 0x441e8000, predicated<reversed<sqsub>>},
	{0xff3fe000, 0x441f8000, predicated<reversed<uqsub>>},
	{0xffffe000, 0x4480a000, predicated_unary<urecpe>},
	{0xffffe000, 0x4481a000, predicated_unary<ursqrte>},
	{0xff3fe000, 0x4404a000, accumulate_pairs<true>, from_half},
	{0xff3fe000, 0x4405a000, accumulate_pairs<false>, from_half},
	{0xff3fe000, 0x4408a000, predicated_unary<sqabs>},
	{0xff3fe000, 0x4409a000, predicated_unary<sqneg>},
	{0xff3fe000, 0x4411a000, pairwise<add>},
	{0xff3fe000, 0x4414a000, pairwise<smax>},
	{0xff3fe000, 0x4415a000, pairwise<umax>},
	{0xff3fe000, 0x4416a000, pairwise<smin>},
	{0xff3fe000, 0x4417a000, pairwise<umin>},
	/* By element. */
	{0xff20fc00, 0x44200000, dot<true, true, true>, from_word},
	{0xff20fc00, 0x44200400, dot<false, false, true>, from_word},
	{0xff20fc00, 0x44200800, accumulate_indexed<mla>},
	{0xff20fc00, 0x44200c00, accumulate_indexed<mls>},
	{0xff20fc00, 0x44201000, accumulate_indexed<sqrdmla<false>>},
	{0xff20fc00, 0x44201400, accumulate_indexed<sqrdmla<true>>},
	{0xffe0fc00, 0x44a01800, dot<false, true, true>},
	{0xffe0fc00, 0x44a01c00, dot<true, false, true>},
	{0xff20f000, 0x44202000, widening_indexed<sqdmlal<false>>, from_word},
	{0xff20f000, 0x44203000, widening_indexed<sqdmlal<true>>, from_word},
	{0xff20f000, 0x44204000, complex_dot<true>, from_word},
	{0xff20f000, 0x44206000, complex_multiply_add_indexed<mla, mls>, from_word},
	{0xff20f000, 0x44207000, complex_multiply_add_indexed<sqrdmla<false>, sqrdmla<true>>, from_word},
	{0xff20f000, 0x44208000, widening_indexed<mlal<true>>, from_word},
	{0xff20f000, 0x44209000, widening_indexed<mlal<false>>, from_word},
	{0xff20f000, 0x4420a000, widening_indexed<mlsl<true>>, from_word},
	{0xff20f000, 0x4420b000, widening_indexed<mlsl<false>>, from_word},
	{0xff20f000, 0x4420c000, widening_indexed<widened<mul, true>>, from_word},
	{0xff20f000, 0x4420d000, widening_indexed<widened<mul, false>>, from_word},
	{0xff20f000, 0x4420e000, widening_indexed<plain<sqdmull>>, from_word},
	{0xff20fc00, 0x4420f000, unpredicated_indexed<sqdmulh>},
	{0xff20fc00, 0x4420f400, unpredicated_indexed<sqrdmulh>},
	{0xff20fc00, 0x4420f800, unpredicated_indexed<mul>},

	/* 0x45: SVE2 widening, narrowing and accumulation. */
	{0xff20f800, 0x45000000, widening<widened<add, true>>, from_half},
	{0xff20f800, 0x45000800, widening<widened<add, false>>, from_half},
	{0xff20f800, 0x45001000, widening<widened<sub, true>>, from_half},
	{0xff20f800, 0x45001800, widening<widened<sub, false>>, from_half},
	{0xff20f800, 0x45003000, widening<widened<sabd, true>>, from_half},
	{0xff20f800, 0x45003800, widening<widened<uabd, false>>, from_half},
	{0xff20f800, 0x45004000, widening_second<add, true>, from_half},
	{0xff20f800, 0x45004800, widening_second<add, false>, from_half},
	{0xff20f800, 0x45005000, widening_second<sub, true>, from_half},
	{0xff20f800, 0x45005800, widening_second<sub, false>, from_half},
	{0xff20f800, 0x45006000, widening<plain<sqdmull>>, from_half},
	{0xff20f800, 0x45006800, widening<plain<pmull>>, 0b1010},
	{0xff20f800, 0x45007000, widening<widened<mul, true>>, from_half},
	{0xff20f800, 0x45007800, widening<widened<mul, false>>, from_half},
	{0xff20fc00, 0x45008000, widening<widened<add, true>, Half::bottom, Half::top>, from_half},
	{0xff20fc00, 0x45008800, widening<widened<sub, true>, Half::bottom, Half::top>, from_half},
	{0xff20fc00, 0x45008c00, widening<widened<sub, true>, Half::top, Half::bottom>, from_half},
	{0xff20f800, 0x45009000, interleaved_eor},
	{0xffe0fc00, 0x45009800, matrix_multiply<true, true>},
	{0xffe0fc00, 0x45809800, matrix_multiply<false, true>},
	{0xffe0fc00, 0x45c09800, matrix_multiply<false, false>},
	{0xffa0f000, 0x4500a000, widening_shift, any_size, has_shift},
	{0xff20fc00, 0x4500b000, unpredicated<bext>},
	{0xff20fc00, 0x4500b400, unpredicated<bdep>},
	{0xff20fc00, 0x4500b800, unpredicated<bgrp>},
	{0xff20f800, 0x4500c000, widening<accumulated<sabd, true>>, from_half},
	{0xff20f800, 0x4500c800, widening<accumulated<uabd, false>>, from_half},
	{0xff20f800, 0x4500d000, add_carry_long},
	{0xff3ef800, 0x4500d800, complex_add},
	{0xff20fc00, 0x4500e000, accumulate_shift<accumulate<asr>, false>, any_size, has_shift},
	{0xff20fc00, 0x4500e400, accumulate_shift<accumulate<lsr>, false>, any_size, has_shift},
	{0xff20fc00, 0x4500e800, accumulate_shift<accumulate<srshr>, false>, any_size, has_shift},
	{0xff20fc00, 0x4500ec00, accumulate_shift<accumulate<urshr>, false>, any_size, has_shift},
	{0xff20fc00, 0x4500f000, accumulate_shift<sri, false>, any_size, has_shift},
	{0xff20fc00, 0x4500f400, accumulate_shift<sli, true>, any_size, has_shift},
	{0xff20fc00, 0x4500f800, unpredicated_accumulate<accumulate<sabd>>},
	{0xff20fc00, 0x4500fc00, unpredicated_accumulate<accumulate<uabd>>},
	{0xffa0f800, 0x45200000, narrowing_shift<Limit::signed_to_unsigned, false>, any_size, has_shift},
	{0xffa0f800, 0x45200800, narrowing_shift<Limit::signed_to_unsigned, true>, any_size, has_shift},
	{0xffa0f800, 0x45201000, narrowing_shift<Limit::none, false>, any_size, has_shift},
	{0xffa0f800, 0x45201800, narrowing_shift<Limit::none, true>, any_size, has_shift},
	{0xffa0f800, 0x45202000, narrowing_shift<Limit::to_signed, false>, any_size, has_shift},
	{0xffa0f800, 0x45202800, narrowing_shift<Limit::to_signed, true>, any_size, has_shift},
	{0xffa0f800, 0x45203000, narrowing_shift<Limit::to_unsigned, false>, any_size, has_shift},
	{0xffa0f800, 0x45203800, narrowing_shift<Limit::to_unsigned, true>, any_size, has_shift},
	{0xffa7f800, 0x45204000, narrowing_extract<Limit::to_signed>, any_size, has_narrow_size},
	{0xffa7f800, 0x45204800, narrowing_extract<Limit::to_unsigned>, any_size, has_narrow_size},
	{0xffa7f800, 0x45205000, narrowing_extract<Limit::signed_to_unsigned>, any_size, has_narrow_size},
	{0xff20f800, 0x45206000, narrowing_high<add, false>, from_half},
	{0xff20f800, 0x45206800, narrowing_high<add, true>, from_half},
	{0xff20f800, 0x45207000, narrowing_high<sub, false>, from_half},
	{0xff20f800, 0x45207800, narrowing_high<sub, true>, from_half},
	{0xff20e000, 0x45208000, match, up_to_half},
	{0xffe0fc00, 0x4520a000, histogram_segment},
	{0xff20e000, 0x4520c000, histogram_count, from_word},

	/* 0x64 and 0x65: floating point. */
	{0xff208000, 0x64000000, fp::complex_multiply_add, from_half},
	{0xff3ee000, 0x64008000, fp::complex_add, from_half},
	{0xff3fe000, 0x64108000, fp::pairwise<fp::add>, from_half},
	{0xff3fe000, 0x64148000, fp::pairwise<fp::extreme<true, true>>, from_half},
	{0xff3fe000, 0x64158000, fp::pairwise<fp::extreme<false, true>>, from_half},
	{0xff3fe000, 0x64168000, fp::pairwise<fp::extreme<true, false>>, from_half},
	{0xff3fe000, 0x64178000, fp::pairwise<fp::extreme<false, false>>, from_half},
	{0xffffe000, 0x6488a000, fp::convert_precision_top<2, 1>},
	{0xffffe000, 0x6489a000, fp::convert_precision_top<1, 2>},
	{0xffffe000, 0x64caa000, fp::convert_precision_top<3, 2>},
	{0xffffe000, 0x64cba000, fp::convert_precision_top<2, 3>},
	{0xff20f800, 0x64200000, fp::multiply_add_indexed},
	{0xff20f000, 0x64201000, fp::complex_multiply_add_indexed, from_word},
	{0xff20fc00, 0x64202000, fp::multiply_indexed},
	{0xffe0d000, 0x64a04000, fp::multiply_add_long<true>},
	{0xffe0d800, 0x64a08000, fp::multiply_add_long<false>},
	{0xff20fc00, 0x65000000, fp::unpredicated<fp::add>, from_half},
	{0xff20fc00, 0x65000400, fp::unpredicated<fp::sub>, from_half},
	{0xff20fc00, 0x65000800, fp::unpredicated<fp::mul>, from_half},
	{0xff20fc00, 0x65001800, fp::unpredicated<fp::step<false>>, from_half},
	{0xff20fc00, 0x65001c00, fp::unpredicated<fp::step<true>>, from_half},
	{0xff3fe000, 0x65002000, fp::reduce<fp::add, Identity::zero>, from_half},
	{0xff3fe000, 0x65042000, fp::reduce<fp::extreme<true, true>, Identity::nan>, from_half},
	{0xff3fe000, 0x65052000, fp::reduce<fp::extreme<false, true>, Identity::nan>, from_half},
	{0xff3fe000, 0x65062000, fp::reduce<fp::extreme<true, false>, Identity::minus_infinity>, from_half},
	{0xff3fe000, 0x65072000, fp::reduce<fp::extreme<false, false>, Identity::plus_infinity>, from_half},
	{0xff3ffc00, 0x650e3000, fp::unpredicated_unary<fp::reciprocal_estimate>, from_half},
	{0xff3ffc00, 0x650f3000, fp::unpredicated_unary<fp::reciprocal_root_estimate>, from_half},
	{0xff3fe010, 0x65102000, fp::compare_elements<fp::compare<Relation::greater_equal>, true, false>, from_half},
	{0xff3fe010, 0x65102010, fp::compare_elements<fp::compare<Relation::greater>, true, false>, from_half},
	{0xff3fe010, 0x65112000, fp::compare_elements<fp::compare<Relation::greater>, true, true>, from_half},
	{0xff3fe010, 0x65112010, fp::compare_elements<fp::compare<Relation::greater_equal>, true, true>, from_half},
	{0xff3fe010, 0x65122000, fp::compare_elements<fp::compare<Relation::equal>, true, false>, from_half},
	{0xff3fe010, 0x65132000, fp::compare_elements<fp::compare<Relation::unequal>, true, false>, from_half},
	{0xff3fe000, 0x65182000, fp::reduce_ordered, from_half},
	{0xff20e010, 0x65004000, fp::compare_elements<fp::compare<Relation::greater_equal>, false, false>, from_half},
	{0xff20e010, 0x65004010, fp::compare_elements<fp::compare<Relation::greater>, false, false>, from_half},
	{0xff20e010, 0x65006000, fp::compare_elements<fp::compare<Relation::equal>, false, false>, from_half},
	{0xff20e010, 0x65006010, fp::compare_elements<fp::compare<Relation::unequal>, false, false>, from_half},
	{0xff20e010, 0x6500c000, fp::compare_elements<fp::compare<Relation::unordered>, false, false>, from_half},
	{0xff20e010, 0x6500c010, fp::compare_elements<fp::compare<Relation::greater_equal, true>, false, false>, from_half},
	{0xff20e010, 0x6500e010, fp::compare_elements<fp::compare<Relation::greater, true>, false, false>, from_half},
	{0xff3fe000, 0x65008000, fp::predicated<fp::add>, from_half},
	{0xff3fe000, 0x65018000, fp::predicated<fp::sub>, from_half},
	{0xff3fe000, 0x65028000, fp::predicated<fp::mul>, from_half},
	{0xff3fe000, 0x65038000, fp::predicated<fp::subr>, from_half},
	{0xff3fe000, 0x65048000, fp::predicated<fp::extreme<true, true>>, from_half},
	{0xff3fe000, 0x65058000, fp::predicated<fp::extreme<false, true>>, from_half},
	{0xff3fe000, 0x65068000, fp::predicated<fp::extreme<true, false>>, from_half},
	{0xff3fe000, 0x65078000, fp::predicated<fp::extreme<false, false>>, from_half},
	{0xff3fe000, 0x65088000, fp::predicated<fp::abd>, from_half},
	{0xff3fe000, 0x65098000, fp::predicated<fp::scale>, from_half},
	{0xff3fe000, 0x650a8000, fp::predicated<fp::mulx>, from_half},
	{0xff3fe000, 0x650c8000, fp::predicated<fp::divr>, from_half},
	{0xff3fe000, 0x650d8000, fp::predicated<fp::div>, from_half},
	{0xff3fe3c0, 0x65188000, fp::predicated_immediate<fp::add, Constant::half>, from_half},
	{0xff3fe3c0, 0x65198000, fp::predicated_immediate<fp::sub, Constant::half>, from_half},
	{0xff3fe3c0, 0x651a8000, fp::predicated_immediate<fp::mul, Constant::twice>, from_half},
	{0xff3fe3c0, 0x651b8000, fp::predicated_immediate<fp::subr, Constant::half>, from_half},
	{0xff3fe3c0, 0x651c8000, fp::predicated_immediate<fp::extreme<true, true>, Constant::zero>, from_half},
	{0xff3fe3c0, 0x651d8000, fp::predicated_immediate<fp::extreme<false, true>, Constant::zero>, from_half},
	{0xff3fe3c0, 0x651e8000, fp::predicated_immediate<fp::extreme<true, false>, Constant::zero>, from_half},
	{0xff3fe3c0, 0x651f8000, fp::predicated_immediate<fp::extreme<false, false>, Constant::zero>, from_half},
	{0xff3fe000, 0x6500a000, fp::predicated_unary<fp::round_integral<0, false>>, from_half},
	{0xff3fe000, 0x6501a000, fp::predicated_unary<fp::round_integral<1, false>>, from_half},
	{0xff3fe000, 0x6502a000, fp::predicated_unary<fp::round_integral<2, false>>, from_half},
	{0xff3fe000, 0x6503a000, fp::predicated_unary<fp::round_integral<3, false>>, from_half},
	{0xff3fe000, 0x6504a000, fp::predicated_unary<fp::round_integral<fp::ties_away, false>>, from_half},
	{0xff3fe000, 0x6506a000, fp::predicated_unary<fp::round_integral<fp::current, true>>, from_half},
	{0xff3fe000, 0x6507a000, fp::predicated_unary<fp::round_integral<fp::current, false>>, from_half},
	{0xff3fe000, 0x650ca000, fp::predicated_unary<fp::reciprocal_exponent>, from_half},
	{0xff3fe000, 0x650da000, fp::predicated_unary<fp::sqrt>, from_half},
	{0xffffe000, 0x6588a000, fp::convert_precision<2, 1>},
	{0xffffe000, 0x6589a000, fp::convert_precision<1, 2>},
	{0xffffe000, 0x65c8a000, fp::convert_precision<3, 1>},
	{0xffffe000, 0x65c9a000, fp::convert_precision<1, 3>},
	{0xffffe000, 0x65caa000, fp::convert_precision<3, 2>},
	{0xffffe000, 0x65cba000, fp::convert_precision<2, 3>},
	{0xfffee000, 0x6552a000, fp::convert_from_integer<1, 1>},
	{0xfffee000, 0x6554a000, fp::convert_from_integer<2, 1>},
	{0xfffee000, 0x6556a000, fp::convert_from_integer<3, 1>},
	{0xfffee000, 0x6594a000, fp::convert_from_integer<2, 2>},
	{0xfffee000, 0x65d0a000, fp::convert_from_integer<2, 3>},
	{0xfffee000, 0x65d4a000, fp::convert_from_integer<3, 2>},
	{0xfffee000, 0x65d6a000, fp::convert_from_integer<3, 3>},
	{0xfffee000, 0x655aa000, fp::convert_to_integer<1, 1>},
	{0xfffee000, 0x655ca000, fp::convert_to_integer<1, 2>},
	{0xfffee000, 0x655ea000, fp::convert_to_integer<1, 3>},
	{0xfffee000, 0x659ca000, fp::convert_to_integer<2, 2>},
	{0xfffee000, 0x65d8a000, fp::convert_to_integer<3, 2>},
	{0xfffee000, 0x65dca000, fp::convert_to_integer<2, 3>},
	{0xfffee000, 0x65dea000, fp::convert_to_integer<3, 3>},
	{0xff200000, 0x65200000, fp::multiply_add, from_half},

	/* 0x84, 0x85, 0xc4 and 0xc5: broadcasts, gathers and prefetches. */
	{0xfe408000, 0x84408000, mem::load_broadcast},
	{0xfe60e010, 0x8400c000, no_operation, any_size, indexed_by_register},
	{0xfe60e010, 0x8400e000, no_operation},
	{0xffa08010, 0x84200000, no_operation},
	{0xffc08010, 0x85c00000, no_operation},
	{0xfe60e010, 0xc400e000, no_operation},
	{0xffa08010, 0xc4200000, no_operation},
	{0xffe08010, 0xc4608000, no_operation},
	{0xfe60c000, 0x84008000, mem::scattered<false, Offsets::scalar, 2, false, 0>, any_size, gathers<2, false, 13>},
	{0xfe20a000, 0x84000000, mem::scattered<false, Offsets::extended, 2, false, 22>, any_size, gathers<2, false, 14>},
	{0xfe20a000, 0x84200000, mem::scattered<false, Offsets::extended, 2, true, 22>, any_size, gathers<2, true, 14>},
	{0xfe60a000, 0x84208000, mem::scattered<false, Offsets::immediate, 2, false, 0>, any_size, gathers<2, false, 14>},
	{0xfe60a000, 0xc4008000, mem::scattered<false, Offsets::scalar, 3, false, 0>, any_size, gathers<3, false, 14>},
	{0xfe20a000, 0xc4000000, mem::scattered<false, Offsets::extended, 3, false, 22>, any_size, gathers<3, false, 14>},
	{0xfe20a000, 0xc4200000, mem::scattered<false, Offsets::extended, 3, true, 22>, any_size, gathers<3, true, 14>},
	{0xfe60a000, 0xc4208000, mem::scattered<false, Offsets::immediate, 3, false, 0>, any_size, gathers<3, false, 14>},
	{0xfe60a000, 0xc4408000, mem::scattered<false, Offsets::whole, 3, false, 0>, any_size, gathers<3, false, 14>},
	{0xfe60a000, 0xc4608000, mem::scattered<false, Offsets::whole, 3, true, 0>, any_size, gathers<3, true, 14>},

	/* 0xa4 and 0xa5: contiguous loads. */
	{0xfe60e000, 0xa4000000, mem::load_quadword<false>, any_size, indexed_by_register},
	{0xfe70e000, 0xa4002000, mem::load_quadword<true>},
	{0xfe00e000, 0xa4004000, mem::contiguous<Contiguous::load, false>, any_size, indexed_by_register},
	{0xfe10e000, 0xa400a000, mem::contiguous<Contiguous::load, true>},
	{0xfe00e000, 0xa400c000, mem::contiguous<Contiguous::load_structure, false>, any_size, indexed_by_register},
	{0xfe10e000, 0xa400e000, mem::contiguous<Contiguous::load_structure, true>},

	/* 0xe4 and 0xe5: stores. */
	{0xfe00e000, 0xe4004000, mem::contiguous<Contiguous::store, false>, any_size, indexed_store_fits},
	{0xfe10e000, 0xe400e000, mem::contiguous<Contiguous::store, true>, any_size, store_fits},
	{0xfe60e000, 0xe4006000, mem::contiguous<Contiguous::store_structure, false>, any_size, indexed_by_register},
	{0xfe00e000, 0xe4006000, mem::contiguous<Contiguous::store_structure, false>, any_size, indexed_structure},
	{0xfe70e000, 0xe410e000, mem::contiguous<Contiguous::store_structure, true>},
	{0xfe10e000, 0xe410e000, mem::contiguous<Contiguous::store_structure, true>, any_size, is_structure},
	{0xfe60e000, 0xe4002000, mem::scattered<true, Offsets::scalar, 3, false, 0>},
	{0xfe60e000, 0xe4402000, mem::scattered<true, Offsets::scalar, 2, false, 0>, any_size, scatters<2, false>},
	{0xfe60a000, 0xe4008000, mem::scattered<true, Offsets::extended, 3, false, 14>},
	{0xfe60a000, 0xe4208000, mem::scattered<true, Offsets::extended, 3, true, 14>, any_size, scatters<3, true>},
	{0xfe60a000, 0xe4408000, mem::scattered<true, Offsets::extended, 2, false, 14>, any_size, scatters<2, false>},
	{0xfe60a000, 0xe4608000, mem::scattered<true, Offsets::extended, 2, true, 14>, any_size, scatters<2, true>},
	{0xfe60e000, 0xe400a000, mem::scattered<true, Offsets::whole, 3, false, 0>},
	{0xfe60e000, 0xe420a000, mem::scattered<true, Offsets::whole, 3, true, 0>, any_size, scatters<3, true>},
	{0xfe60e000, 0xe440a000, mem::scattered<true, Offsets::immediate, 3, false, 0>},
	{0xfe60e000, 0xe460a000, mem::scattered<true, Offsets::immediate, 2, false, 0>, any_size, scatters<2, false>},
};
// clang-format on

/* The rows a word can match, by its bits 31:29, 24 and 15:13. */
constexpr unsigned bucket_count = 128U;

[[nodiscard]] constexpr unsigned bucket_of(u32 word) noexcept
{
	return ((word >> 29) << 4U) | (bits(word, 24, 1) << 3U) |
		bits(word, 13, 3);
}
[[nodiscard]] constexpr u32 bucket_word(unsigned bucket) noexcept
{
	return ((bucket >> 4U) << 29) | (0b0010U << 25) |
		(((bucket >> 3U) & 1U) << 24) | ((bucket & 7U) << 13);
}
[[nodiscard]] constexpr bool in_bucket(const Row &row, unsigned bucket) noexcept
{
	constexpr u32 key = 0xff00'e000U;
	return ((bucket_word(bucket) ^ row.value) & row.mask & key) == 0U;
}
[[nodiscard]] consteval unsigned bucket_entries() noexcept
{
	unsigned count = 0;
	for (unsigned bucket = 0; bucket < bucket_count; ++bucket)
		for (const auto &row : rows)
			count += in_bucket(row, bucket) ? 1U : 0U;
	return count;
}

struct Index final {
	std::array<u16, bucket_count + 1U> first{};
	std::array<u16, bucket_entries()> row{};
};
[[nodiscard]] consteval Index build_index() noexcept
{
	Index result;
	u16 next = 0;
	for (unsigned bucket = 0; bucket < bucket_count; ++bucket) {
		result.first[bucket] = next;
		for (u16 i = 0; i < std::size(rows); ++i)
			if (in_bucket(rows[i], bucket))
				result.row[next++] = i;
	}
	result.first[bucket_count] = next;
	return result;
}
constexpr Index row_index = build_index();

[[nodiscard]] const Row *find(u32 word) noexcept
{
	/* The SVE words are those with bits 28:25 = 0010. */
	if (bits(word, 25, 4) != 0b0010U)
		return nullptr;
	const unsigned bucket = bucket_of(word);
	for (unsigned i = row_index.first[bucket];
		i < row_index.first[bucket + 1U]; ++i)
		if (rows[row_index.row[i]].matches(word))
			return &rows[row_index.row[i]];
	return nullptr;
}

} // namespace

bool sm0_vector_word(std::uint32_t word) noexcept
{
	return find(word) != nullptr;
}

Sm0Result execute_sm0_vector(CpuState &cpu, std::uint32_t word,
	Sm0Memory &memory) noexcept
{
	const Row *row = find(word);
	if (row == nullptr)
		return {.event = Sm0Event::fatal};
	cpu.access_fp_state();
	Machine machine{cpu, memory};
	row->handler(machine, word);
	return machine.result;
}

} // namespace uml::cpu::arm64::detail
