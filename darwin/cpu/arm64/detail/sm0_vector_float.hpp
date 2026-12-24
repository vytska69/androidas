// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#include "cpu/arm64/detail/floating_conversion.hpp"
#include "cpu/arm64/detail/floating_integer_conversion.hpp"
#include "cpu/arm64/detail/sm0_vector_integer.hpp"
#include "cpu/arm64/detail/sm0_vector_machine.hpp"

/*
 * The floating-point SVE words outside streaming mode (sm0_vector.cpp), in
 * software for half, single and double precision. They follow FPCR's RMode,
 * FZ, FZ16 and DN and accumulate FPSR's exception flags. Not modelled:
 * the trap enables, whose exceptions only accumulate, and the FEAT_AFP
 * controls FIZ, AH and NEP, which read as zero here.
 */

namespace uml::cpu::arm64::detail::sm0::floating {

using floating_conversion_detail::Class;
using floating_conversion_detail::Unpacked;
using ::uml::cpu::arm64::detail::floating_bits::format;

inline constexpr u32 invalid_operation = 1U << 0;
inline constexpr u32 divide_by_zero = 1U << 1;
inline constexpr u32 overflow = 1U << 2;
inline constexpr u32 underflow = 1U << 3;
inline constexpr u32 inexact = 1U << 4;

inline constexpr u32 half_flush = 1U << 19;
inline constexpr u32 flush = 1U << 24;
inline constexpr u32 default_nan_control = 1U << 25;
inline constexpr u32 alternative_half = 1U << 26;

/* The operations of one element width under the guest's FPCR, with the flags
 * they raised. */
struct Unit final {
	unsigned width{};
	u32 fpcr{};
	u32 raised{};

	[[nodiscard]] u64 sign_bit() const noexcept
	{
		return u64{1} << (width - 1U);
	}
	[[nodiscard]] unsigned rounding() const noexcept
	{
		return bits(fpcr, 22, 2);
	}
	[[nodiscard]] bool flushes() const noexcept
	{
		return (fpcr & (width == 16U ? half_flush : flush)) != 0U;
	}
	[[nodiscard]] u64 zero(bool negative) const noexcept
	{
		return negative ? sign_bit() : 0U;
	}
	[[nodiscard]] u64 infinity(bool negative) const noexcept
	{
		return floating_conversion_detail::infinity(width, negative);
	}
	[[nodiscard]] u64 default_nan() const noexcept
	{
		return infinity(false) |
			(u64{1} << (format(width).fraction_bits - 1U));
	}
	/* +2^exponent. */
	[[nodiscard]] u64 power(int exponent) const noexcept
	{
		const auto shape = format(width);
		return static_cast<u64>(exponent + shape.bias)
			<< shape.fraction_bits;
	}

	[[nodiscard]] u64 invalid() noexcept
	{
		raised |= invalid_operation;
		return default_nan();
	}

	/* FPUnpack(). */
	[[nodiscard]] Unpacked unpack(u64 input) noexcept
	{
		auto value = floating_conversion_detail::unpack(input, width,
			fpcr & ~alternative_half, raised);
		if (width == 16U && value.type == Class::denormal && flushes())
			value = {zero(value.sign), 0U, 0, Class::zero, value.sign};
		return value;
	}

	[[nodiscard]] static bool is_nan(const Unpacked &value) noexcept
	{
		return value.type == Class::quiet_nan ||
			value.type == Class::signaling_nan;
	}

	/* FPProcessNaN(). */
	[[nodiscard]] u64 process_nan(const Unpacked &value) noexcept
	{
		if (value.type == Class::signaling_nan)
			raised |= invalid_operation;
		if ((fpcr & default_nan_control) != 0U)
			return default_nan();
		return value.bits | (u64{1} << (format(width).fraction_bits - 1U));
	}

	[[nodiscard]] static int bit_length(u128 value) noexcept
	{
		const auto high = static_cast<u64>(value >> 64);
		return high != 0U ? 64 + std::bit_width(high) :
			std::bit_width(static_cast<u64>(value));
	}

	/* A right shift whose lost bits stay in bit 0. */
	[[nodiscard]] static u128 shift_sticky(u128 value, int shift) noexcept
	{
		if (shift >= 127)
			return value != 0U ? 1U : 0U;
		const u128 lost = value & ((static_cast<u128>(1) << shift) - 1U);
		return (value >> shift) | (lost != 0U ? 1U : 0U);
	}

	/* FPProcessNaNs(): the first signaling NaN, else the first quiet one. */
	template<typename... Values>
	[[nodiscard]] bool process_nans(u64 &result,
		const Values &...values) noexcept
	{
		for (const auto type : {Class::signaling_nan, Class::quiet_nan})
			for (const auto *value : {&values...})
				if (value->type == type) {
					result = process_nan(*value);
					return true;
				}
		return false;
	}

	/* FPRound() of magnitude * 2^exponent; bit 0 may be sticky. A long
	 * magnitude is cut to 60 bits first: round_to_format() takes a shift
	 * that empties 64 bits for less than half a unit. */
	[[nodiscard]] u64 round(bool negative, u128 magnitude,
		int exponent) noexcept
	{
		constexpr int kept = 60;
		const int excess = bit_length(magnitude) - kept;
		if (excess > 0) {
			magnitude = shift_sticky(magnitude, excess);
			exponent += excess;
		}
		const auto rounded = floating_conversion_detail::round_to_format(
			static_cast<u64>(magnitude), exponent, negative, width,
			rounding(), flushes(), false, 0U);
		raised |= rounded.exceptions;
		return rounded.bits;
	}

	/* A finite value as magnitude * 2^exponent. */
	struct Exact final {
		bool negative{};
		u128 magnitude{};
		int exponent{};
	};

	/* The rounded sum of two exact values. Both are aligned below bit 125,
	 * where a product of two significands stays exact, so a bit is lost to
	 * the sticky one only when the exponents lie far apart. */
	[[nodiscard]] u64 round_sum(Exact a, Exact b) noexcept
	{
		if (a.magnitude == 0U && b.magnitude == 0U)
			return zero(a.negative == b.negative ? a.negative :
				rounding() == 2U);
		if (a.magnitude == 0U)
			return round(b.negative, b.magnitude, b.exponent);
		if (b.magnitude == 0U)
			return round(a.negative, a.magnitude, a.exponent);
		normalize(a);
		normalize(b);
		if (a.exponent < b.exponent)
			std::swap(a, b);
		const int exponent = a.exponent;
		b.magnitude = shift_sticky(b.magnitude, exponent - b.exponent);
		if (a.negative == b.negative)
			return round(a.negative, a.magnitude + b.magnitude,
				exponent);
		if (a.magnitude == b.magnitude)
			return zero(rounding() == 2U);
		if (a.magnitude < b.magnitude)
			std::swap(a, b);
		return round(a.negative, a.magnitude - b.magnitude,
			exponent);
	}

	static void normalize(Exact &value) noexcept
	{
		const int shift = 125 - bit_length(value.magnitude);
		value.magnitude <<= shift;
		value.exponent -= shift;
	}

	/* The rounded value of addend + n * m, for operands that are neither a
	 * NaN nor an infinity. `halve` halves it before the rounding. */
	[[nodiscard]] u64 round_fused(const Unpacked &addend, const Unpacked &n,
		const Unpacked &m, bool halve = false) noexcept
	{
		const int less = halve ? 1 : 0;
		return round_sum(
			{addend.sign, addend.significand, addend.exponent - less},
			{n.sign != m.sign,
				static_cast<u128>(n.significand) * m.significand,
				n.exponent + m.exponent - less});
	}
};

using Operation = u64 (*)(Unit &, u64 n, u64 m) noexcept;
using Function = u64 (*)(Unit &, u64 n) noexcept;

inline u64 add(Unit &f, u64 n, u64 m) noexcept
{
	const auto a = f.unpack(n);
	const auto b = f.unpack(m);
	u64 result = 0;
	if (f.process_nans(result, a, b))
		return result;
	const bool infinite_a = a.type == Class::infinity;
	const bool infinite_b = b.type == Class::infinity;
	if (infinite_a && infinite_b && a.sign != b.sign)
		return f.invalid();
	if (infinite_a || infinite_b)
		return f.infinity(infinite_a ? a.sign : b.sign);
	return f.round_sum({a.sign, a.significand, a.exponent},
		{b.sign, b.significand, b.exponent});
}
/* FPSub() negates no NaN operand, so it is not add() of a negated one. */
inline u64 sub(Unit &f, u64 n, u64 m) noexcept
{
	const auto a = f.unpack(n);
	const auto b = f.unpack(m);
	u64 result = 0;
	if (f.process_nans(result, a, b))
		return result;
	const bool infinite_a = a.type == Class::infinity;
	const bool infinite_b = b.type == Class::infinity;
	if (infinite_a && infinite_b && a.sign == b.sign)
		return f.invalid();
	if (infinite_a || infinite_b)
		return f.infinity(infinite_a ? a.sign : !b.sign);
	return f.round_sum({a.sign, a.significand, a.exponent},
		{!b.sign, b.significand, b.exponent});
}
inline u64 subr(Unit &f, u64 n, u64 m) noexcept { return sub(f, m, n); }
inline u64 abd(Unit &f, u64 n, u64 m) noexcept
{
	return sub(f, n, m) & ~f.sign_bit();
}

template<bool extended>
u64 multiply(Unit &f, u64 n, u64 m) noexcept
{
	const auto a = f.unpack(n);
	const auto b = f.unpack(m);
	u64 result = 0;
	if (f.process_nans(result, a, b))
		return result;
	const bool negative = a.sign != b.sign;
	const bool infinite =
		a.type == Class::infinity || b.type == Class::infinity;
	const bool zero = a.type == Class::zero || b.type == Class::zero;
	if (infinite && zero)
		return extended ? f.power(1) | f.zero(negative) : f.invalid();
	if (infinite)
		return f.infinity(negative);
	if (zero)
		return f.zero(negative);
	return f.round(negative, static_cast<u128>(a.significand) *
		b.significand, a.exponent + b.exponent);
}
inline u64 mul(Unit &f, u64 n, u64 m) noexcept
{
	return multiply<false>(f, n, m);
}
inline u64 mulx(Unit &f, u64 n, u64 m) noexcept
{
	return multiply<true>(f, n, m);
}

inline u64 div(Unit &f, u64 n, u64 m) noexcept
{
	const auto a = f.unpack(n);
	const auto b = f.unpack(m);
	u64 result = 0;
	if (f.process_nans(result, a, b))
		return result;
	const bool negative = a.sign != b.sign;
	if (a.type == b.type &&
	    (a.type == Class::infinity || a.type == Class::zero))
		return f.invalid();
	if (a.type == Class::infinity || b.type == Class::zero) {
		if (a.type != Class::infinity)
			f.raised |= divide_by_zero;
		return f.infinity(negative);
	}
	if (a.type == Class::zero || b.type == Class::infinity)
		return f.zero(negative);
	const int shift_a = std::countl_zero(a.significand);
	const int shift_b = std::countl_zero(b.significand);
	const u128 dividend = static_cast<u128>(a.significand << shift_a) << 63;
	const u64 divisor = b.significand << shift_b;
	const u128 quotient = dividend / divisor;
	return f.round(negative,
		quotient | (quotient * divisor != dividend ? 1U : 0U),
		(a.exponent - shift_a) - (b.exponent - shift_b) - 63);
}
inline u64 divr(Unit &f, u64 n, u64 m) noexcept { return div(f, m, n); }

inline u64 sqrt(Unit &f, u64 n) noexcept
{
	const auto a = f.unpack(n);
	if (Unit::is_nan(a))
		return f.process_nan(a);
	if (a.type == Class::zero)
		return f.zero(a.sign);
	if (a.sign)
		return f.invalid();
	if (a.type == Class::infinity)
		return f.infinity(false);
	int shift = std::countl_zero(a.significand) + 62;
	if (((a.exponent - shift) & 1) != 0)
		--shift;
	u128 rest = static_cast<u128>(a.significand) << shift;
	u128 root = 0;
	for (u128 place = static_cast<u128>(1) << 124; place != 0U; place >>= 2) {
		if (rest >= root + place) {
			rest -= root + place;
			root = (root >> 1) + place;
		} else {
			root >>= 1;
		}
	}
	return f.round(false, root << 1 | (rest != 0U ? 1U : 0U),
		(a.exponent - shift) / 2 - 1);
}

/* Orders two unpacked values that are not NaN. */
[[nodiscard]] inline int order(const Unit &f, const Unpacked &a,
	const Unpacked &b) noexcept
{
	const auto number = [&](const Unpacked &value) noexcept {
		const auto magnitude =
			static_cast<i64>(value.bits & ~f.sign_bit());
		return value.sign ? -magnitude : magnitude;
	};
	const i64 left = number(a);
	const i64 right = number(b);
	return left < right ? -1 : left > right ? 1 : 0;
}

template<bool maximum, bool number>
u64 extreme(Unit &f, u64 n, u64 m) noexcept
{
	auto a = f.unpack(n);
	auto b = f.unpack(m);
	if constexpr (number) {
		const auto absent = [&]() noexcept {
			return Unpacked{f.infinity(maximum), 0U, 0,
				Class::infinity, maximum};
		};
		if (a.type == Class::quiet_nan && b.type != Class::quiet_nan)
			a = absent();
		else if (a.type != Class::quiet_nan &&
			b.type == Class::quiet_nan)
			b = absent();
	}
	u64 result = 0;
	if (f.process_nans(result, a, b))
		return result;
	if (a.type == Class::zero && b.type == Class::zero)
		return f.zero(maximum ? a.sign && b.sign : a.sign || b.sign);
	const bool first = maximum ? order(f, a, b) > 0 : order(f, a, b) < 0;
	return first ? a.bits : b.bits;
}

/* The comparisons, as a truth value. */
enum class Relation : u8 { equal, unequal, greater_equal, greater, unordered };

template<Relation relation, bool magnitudes = false>
u64 compare(Unit &f, u64 n, u64 m) noexcept
{
	if constexpr (magnitudes) {
		n &= ~f.sign_bit();
		m &= ~f.sign_bit();
	}
	const auto a = f.unpack(n);
	const auto b = f.unpack(m);
	constexpr bool quiet = relation == Relation::equal ||
		relation == Relation::unequal || relation == Relation::unordered;
	if (Unit::is_nan(a) || Unit::is_nan(b)) {
		if (!quiet || a.type == Class::signaling_nan ||
		    b.type == Class::signaling_nan)
			f.raised |= invalid_operation;
		return relation == Relation::unequal ||
			relation == Relation::unordered;
	}
	switch (relation) {
	case Relation::equal: return order(f, a, b) == 0;
	case Relation::unequal: return order(f, a, b) != 0;
	case Relation::greater_equal: return order(f, a, b) >= 0;
	case Relation::greater: return order(f, a, b) > 0;
	default: return 0;
	}
}

/* FPMulAdd(): d + n * m with one rounding. */
inline u64 fused(Unit &f, u64 d, u64 n, u64 m) noexcept
{
	const auto c = f.unpack(d);
	const auto a = f.unpack(n);
	const auto b = f.unpack(m);
	const bool infinite =
		a.type == Class::infinity || b.type == Class::infinity;
	const bool zero = a.type == Class::zero || b.type == Class::zero;
	u64 result = 0;
	const bool found = f.process_nans(result, c, a, b);
	if (c.type == Class::quiet_nan && infinite && zero)
		return f.invalid();
	if (found)
		return result;
	const bool negative = a.sign != b.sign;
	const bool infinite_addend = c.type == Class::infinity;
	if ((infinite && zero) ||
	    (infinite_addend && infinite && c.sign != negative))
		return f.invalid();
	if (infinite_addend || infinite)
		return f.infinity(infinite_addend ? c.sign : negative);
	return f.round_fused(c, a, b);
}

/* FPRecipStepFused() and FPRSqrtStepFused(): 2 - n * m and (3 - n * m) / 2. */
template<bool root>
u64 step(Unit &f, u64 n, u64 m) noexcept
{
	const auto a = f.unpack(n ^ f.sign_bit());
	const auto b = f.unpack(m);
	u64 result = 0;
	if (f.process_nans(result, a, b))
		return result;
	const bool infinite =
		a.type == Class::infinity || b.type == Class::infinity;
	const bool zero = a.type == Class::zero || b.type == Class::zero;
	if (infinite && zero)
		return root ? f.power(0) |
				(u64{1} << (format(f.width).fraction_bits - 1U)) :
			f.power(1);
	if (infinite)
		return f.infinity(a.sign != b.sign);
	const Unpacked constant{0U, root ? 3U : 2U, 0, Class::finite, false};
	return f.round_fused(constant, a, b, root);
}

/* FSCALE: n * 2^m for the signed integer m. */
inline u64 scale(Unit &f, u64 n, u64 m) noexcept
{
	const auto a = f.unpack(n);
	if (Unit::is_nan(a))
		return f.process_nan(a);
	if (a.type == Class::zero)
		return f.zero(a.sign);
	if (a.type == Class::infinity)
		return f.infinity(a.sign);
	const i64 exponent = std::clamp<i64>(sx(m, f.width), -8192, 8192);
	return f.round(a.sign, a.significand,
		a.exponent + static_cast<int>(exponent));
}

/* FRINT[NPMZA] and, with the mode of FPCR, FRINTI and FRINTX. */
inline constexpr unsigned ties_away = 4U;
inline constexpr unsigned current = 5U;

template<unsigned mode, bool exact>
u64 round_integral(Unit &f, u64 n) noexcept
{
	const auto a = f.unpack(n);
	if (Unit::is_nan(a))
		return f.process_nan(a);
	if (a.type == Class::zero || a.type == Class::infinity)
		return a.bits;
	if (a.exponent >= 0)
		return a.bits;
	const int shift = -a.exponent;
	u64 magnitude = 0;
	bool lost = true;
	if constexpr (mode == ties_away) {
		const u64 half = shift <= 64 ? u64{1} << (shift - 1) : 0U;
		magnitude = shift < 64 ? a.significand >> shift : 0U;
		lost = shift >= 64 ||
			(a.significand & mask(static_cast<unsigned>(shift))) != 0U;
		if ((a.significand & half) != 0U)
			++magnitude;
	} else {
		const auto rounded = floating_conversion_detail::round_shift_right(
			a.significand, shift, mode == current ? f.rounding() : mode,
			a.sign);
		magnitude = rounded.value;
		lost = rounded.inexact;
	}
	if (exact && lost)
		f.raised |= inexact;
	return magnitude == 0U ? f.zero(a.sign) : f.round(a.sign, magnitude, 0);
}

/* FPRecpX(). */
inline u64 reciprocal_exponent(Unit &f, u64 n) noexcept
{
	const auto a = f.unpack(n);
	if (Unit::is_nan(a))
		return f.process_nan(a);
	const auto shape = format(f.width);
	const u64 ones = mask(shape.exponent_bits);
	const u64 exponent = (n >> shape.fraction_bits) & ones;
	return f.zero(a.sign) |
		((exponent == 0U ? ones - 1U : ~exponent & ones)
			<< shape.fraction_bits);
}

/* FPRecipEstimate(). */
inline u64 reciprocal_estimate(Unit &f, u64 n) noexcept
{
	const auto a = f.unpack(n);
	if (Unit::is_nan(a))
		return f.process_nan(a);
	if (a.type == Class::infinity)
		return f.zero(a.sign);
	if (a.type == Class::zero) {
		f.raised |= divide_by_zero;
		return f.infinity(a.sign);
	}
	const auto shape = format(f.width);
	/* The value is 1.fraction * 2^exponent. */
	const int shift = std::countl_zero(a.significand);
	const int exponent = 63 - shift + a.exponent;
	const u64 significand = a.significand << shift;
	const int smallest = 1 - shape.bias;
	if (exponent < smallest - 2) {
		f.raised |= overflow | inexact;
		const bool to_infinity = f.rounding() == 0U ||
			f.rounding() == (a.sign ? 2U : 1U);
		return to_infinity ? f.infinity(a.sign) :
			floating_conversion_detail::max_normal(f.width, a.sign);
	}
	if (f.flushes() && exponent >= -smallest) {
		f.raised |= underflow;
		return f.zero(a.sign);
	}
	const u64 estimate = integer::reciprocal_estimate(
		static_cast<unsigned>(significand >> 55));
	/* estimate / 2^8 * 2^(-1 - exponent), which is exact. */
	const int result = -1 - exponent;
	const u64 fraction = estimate << (shape.fraction_bits - 8U);
	if (result >= smallest)
		return f.zero(a.sign) |
			(static_cast<u64>(result + shape.bias)
				<< shape.fraction_bits) |
			(fraction & mask(shape.fraction_bits));
	return f.zero(a.sign) | (fraction >> (smallest - result));
}

/* FPRSqrtEstimate(). */
inline u64 reciprocal_root_estimate(Unit &f, u64 n) noexcept
{
	const auto a = f.unpack(n);
	if (Unit::is_nan(a))
		return f.process_nan(a);
	if (a.type == Class::zero) {
		f.raised |= divide_by_zero;
		return f.infinity(a.sign);
	}
	if (a.sign)
		return f.invalid();
	if (a.type == Class::infinity)
		return f.zero(false);
	const auto shape = format(f.width);
	const int shift = std::countl_zero(a.significand);
	const int exponent = 63 - shift + a.exponent + shape.bias;
	const u64 fraction = (a.significand << shift) << 1;
	const bool even = (exponent & 1) == 0;
	const auto scaled = static_cast<unsigned>(even ?
		256U | (fraction >> 56) : 128U | (fraction >> 57));
	const int result = (3 * shape.bias - 1 - exponent) >> 1;
	const u64 estimate = integer::reciprocal_root_estimate(scaled) & 255U;
	return (static_cast<u64>(result) << shape.fraction_bits) |
		(estimate << (shape.fraction_bits - 8U));
}

[[nodiscard]] inline Unit unit(const Machine &m, unsigned size) noexcept
{
	return {.width = 8U << size, .fpcr = m.cpu.fpcr};
}
inline void commit(Machine &m, const Unit &f) noexcept
{
	m.cpu.fpsr |= f.raised;
}

/* Applies `operation` to the active elements; the others keep `inactive`. */
template<typename Each>
void each_active(Machine &m, u32 word, u32 governing, unsigned size,
	const Vector &inactive, Each &&operation) noexcept
{
	Unit f = unit(m, size);
	Vector result = inactive;
	for (unsigned e = 0; e < (vector_size >> size); ++e)
		if (active(governing, e, size))
			result.set_element(e, size, operation(f, e));
	commit(m, f);
	m.set_z(rd(word), result);
}

template<Operation operation>
void unpredicated(Machine &m, u32 word) noexcept
{
	const unsigned size = size_of(word);
	const Vector n = m.z(rn(word));
	const Vector o = m.z(rm(word));
	each_active(m, word, 0xffffU, size, {}, [&](Unit &f, unsigned e) {
		return operation(f, n.element(e, size), o.element(e, size));
	});
}

template<Function function>
void unpredicated_unary(Machine &m, u32 word) noexcept
{
	const unsigned size = size_of(word);
	const Vector n = m.z(rn(word));
	each_active(m, word, 0xffffU, size, {}, [&](Unit &f, unsigned e) {
		return function(f, n.element(e, size));
	});
}

/* Zm's element that a by-element word names, in every element. */
[[nodiscard]] inline Vector indexed(const Machine &m, u32 word) noexcept
{
	switch (size_of(word)) {
	case 3:
		return replicate(m.z(bits(word, 16, 4)).element(bits(word, 20, 1),
			3), 3);
	case 2:
		return replicate(m.z(bits(word, 16, 3)).element(bits(word, 19, 2),
			2), 2);
	default:
		return replicate(m.z(bits(word, 16, 3)).element(
			(bits(word, 22, 1) << 2) | bits(word, 19, 2), 1), 1);
	}
}
[[nodiscard]] constexpr unsigned indexed_size(u32 word) noexcept
{
	return std::max(1U, size_of(word));
}

inline void multiply_indexed(Machine &m, u32 word) noexcept
{
	const unsigned size = indexed_size(word);
	const Vector n = m.z(rn(word));
	const Vector o = indexed(m, word);
	each_active(m, word, 0xffffU, size, {}, [&](Unit &f, unsigned e) {
		return mul(f, n.element(e, size), o.element(e, size));
	});
}

template<Operation operation>
void predicated(Machine &m, u32 word) noexcept
{
	const unsigned size = size_of(word);
	const Vector n = m.z(rd(word));
	const Vector o = m.z(rn(word));
	each_active(m, word, m.p(pg(word)), size, n, [&](Unit &f, unsigned e) {
		return operation(f, n.element(e, size), o.element(e, size));
	});
}

/* The immediate forms: bit 5 chooses between two constants, 0.0 and 1.0
 * (zero), 0.5 and 1.0 (half) or 0.5 and 2.0 (double). */
enum class Constant : u8 { zero, half, twice };

template<Operation operation, Constant constant>
void predicated_immediate(Machine &m, u32 word) noexcept
{
	const unsigned size = size_of(word);
	const Vector n = m.z(rd(word));
	const Unit shape = unit(m, size);
	const bool second = bit(word, 5);
	const u64 value = second ?
		shape.power(constant == Constant::twice ? 1 : 0) :
		constant == Constant::zero ? 0U : shape.power(-1);
	each_active(m, word, m.p(pg(word)), size, n, [&](Unit &f, unsigned e) {
		return operation(f, n.element(e, size), value);
	});
}

template<Function function>
void predicated_unary(Machine &m, u32 word) noexcept
{
	const unsigned size = size_of(word);
	const Vector n = m.z(rn(word));
	each_active(m, word, m.p(pg(word)), size, m.z(rd(word)),
		[&](Unit &f, unsigned e) {
			return function(f, n.element(e, size));
		});
}

/* The four signs of a fused multiply-add: `negate` changes the product's and
 * `negate_addend` the addend's. */
[[nodiscard]] inline u64 signed_fused(Unit &f, u64 d, u64 n, u64 m,
	bool negate, bool negate_addend) noexcept
{
	return fused(f, d ^ (negate_addend ? f.sign_bit() : 0U),
		n ^ (negate ? f.sign_bit() : 0U), m);
}

/* FMLA, FMLS, FNMLA and FNMLS (bits 14:13), and with bit 15 FMAD, FMSB,
 * FNMAD and FNMSB, whose destination is a factor. */
inline void multiply_add(Machine &m, u32 word) noexcept
{
	const unsigned size = size_of(word);
	const unsigned op = bits(word, 13, 2);
	const bool negate = op == 1U || op == 2U;
	const bool negate_addend = op >= 2U;
	const bool to_factor = bit(word, 15);
	const Vector d = m.z(rd(word));
	const Vector addend = to_factor ? m.z(rm(word)) : d;
	const Vector n = to_factor ? d : m.z(rn(word));
	const Vector o = to_factor ? m.z(rn(word)) : m.z(rm(word));
	each_active(m, word, m.p(pg(word)), size, d, [&](Unit &f, unsigned e) {
		return signed_fused(f, addend.element(e, size),
			n.element(e, size), o.element(e, size), negate,
			negate_addend);
	});
}

inline void multiply_add_indexed(Machine &m, u32 word) noexcept
{
	const unsigned size = indexed_size(word);
	const Vector d = m.z(rd(word));
	const Vector n = m.z(rn(word));
	const Vector o = indexed(m, word);
	each_active(m, word, 0xffffU, size, {}, [&](Unit &f, unsigned e) {
		return signed_fused(f, d.element(e, size), n.element(e, size),
			o.element(e, size), bit(word, 10), false);
	});
}

/* FMLALB, FMLALT, FMLSLB and FMLSLT, single from half. */
template<bool by_element>
void multiply_add_long(Machine &m, u32 word) noexcept
{
	const Vector d = m.z(rd(word));
	const Vector n = m.z(rn(word));
	const Vector o = by_element ? replicate(m.z(bits(word, 16, 3)).element(
		(bits(word, 19, 2) << 1) | bits(word, 11, 1), 1), 1) :
		m.z(rm(word));
	const unsigned top = bits(word, 10, 1);
	const bool subtract = bit(word, 13);
	each_active(m, word, 0xffffU, 2, {}, [&](Unit &f, unsigned e) {
		/* FPUnpack() of each half under FZ16, then an exact widening. */
		Unit half{.width = 16U, .fpcr = f.fpcr};
		const auto widened = [&](u64 value) noexcept {
			const auto a = half.unpack(value);
			const u64 sign = f.zero(a.sign);
			if (Unit::is_nan(a))
				/* A signaling NaN stays one: bit 9 is kept. */
				return sign | f.infinity(false) |
					((value & 0x3ffU) << 13);
			if (a.type == Class::zero)
				return sign;
			if (a.type == Class::infinity)
				return f.infinity(a.sign);
			Unit exact{.width = 32U};
			return exact.round(a.sign, a.significand, a.exponent);
		};
		return signed_fused(f, d.element(e, 2),
			widened(n.element(2 * e + top, 1)),
			widened(o.element(2 * e + top, 1)), subtract, false);
	});
}

/* FCADD: adds Zm rotated by 90 or 270 degrees. */
inline void complex_add(Machine &m, u32 word) noexcept
{
	const unsigned size = size_of(word);
	const bool three_quarters = bit(word, 16);
	const Vector n = m.z(rd(word));
	const Vector o = m.z(rn(word));
	each_active(m, word, m.p(pg(word)), size, n, [&](Unit &f, unsigned e) {
		const bool real = (e & 1U) == 0U;
		const u64 other = o.element(e ^ 1U, size) ^
			(real != three_quarters ? f.sign_bit() : 0U);
		return add(f, n.element(e, size), other);
	});
}

[[nodiscard]] inline u64 complex_element(Unit &f, const Vector &d,
	const Vector &n, const Vector &o, unsigned e, unsigned size,
	unsigned rotation) noexcept
{
	const bool real = (e & 1U) == 0U;
	const unsigned pair = e & ~1U;
	const unsigned a = rotation & 1U;
	const bool negate = real ? rotation == 1U || rotation == 2U :
		rotation >= 2U;
	/* The negated factor is Zm's, which decides the sign of a NaN. */
	return fused(f, d.element(e, size), n.element(pair + a, size),
		o.element(pair + (real ? a : 1U - a), size) ^
			(negate ? f.sign_bit() : 0U));
}

inline void complex_multiply_add(Machine &m, u32 word) noexcept
{
	const unsigned size = size_of(word);
	const Vector d = m.z(rd(word));
	const Vector n = m.z(rn(word));
	const Vector o = m.z(rm(word));
	each_active(m, word, m.p(pg(word)), size, d, [&](Unit &f, unsigned e) {
		return complex_element(f, d, n, o, e, size, bits(word, 13, 2));
	});
}

inline void complex_multiply_add_indexed(Machine &m, u32 word) noexcept
{
	const bool single = bit(word, 22);
	const unsigned size = single ? 2U : 1U;
	const Vector d = m.z(rd(word));
	const Vector n = m.z(rn(word));
	const Vector o = single ?
		replicate(m.z(bits(word, 16, 4)).element(bits(word, 20, 1), 3), 3) :
		replicate(m.z(bits(word, 16, 3)).element(bits(word, 19, 2), 2), 2);
	each_active(m, word, 0xffffU, size, {}, [&](Unit &f, unsigned e) {
		return complex_element(f, d, n, o, e, size, bits(word, 10, 2));
	});
}

/* FADDP, FMAXP and the like: pairs of Zdn, then of Zm. */
template<Operation operation>
void pairwise(Machine &m, u32 word) noexcept
{
	const unsigned size = size_of(word);
	const Vector n = m.z(rd(word));
	const Vector o = m.z(rn(word));
	each_active(m, word, m.p(pg(word)), size, n, [&](Unit &f, unsigned e) {
		const Vector &source = (e & 1U) == 0U ? n : o;
		return operation(f, source.element(e & ~1U, size),
			source.element(e | 1U, size));
	});
}

/* The recursive reductions, with `identity` in the inactive elements. */
enum class Identity : u8 { zero, nan, plus_infinity, minus_infinity };

template<Operation operation, Identity identity>
void reduce(Machine &m, u32 word) noexcept
{
	const unsigned size = size_of(word);
	Unit f = unit(m, size);
	const u64 neutral = identity == Identity::zero ? 0U :
		identity == Identity::nan ? f.default_nan() :
			f.infinity(identity == Identity::minus_infinity);
	const Vector n = select(m.p(pg(word)), m.z(rn(word)),
		replicate(neutral, size), size);
	std::array<u64, 8> value{};
	unsigned count = vector_size >> size;
	for (unsigned e = 0; e < count; ++e)
		value[e] = n.element(e, size);
	for (; count > 1U; count /= 2U)
		for (unsigned e = 0; e < count / 2U; ++e)
			value[e] = operation(f, value[2 * e], value[2 * e + 1]);
	commit(m, f);
	Vector result;
	result.set_element(0, size, value[0]);
	m.set_z(rd(word), result);
}

/* FADDA: a strictly ordered sum that starts at V_dn. */
inline void reduce_ordered(Machine &m, u32 word) noexcept
{
	const unsigned size = size_of(word);
	Unit f = unit(m, size);
	const u32 governing = m.p(pg(word));
	const Vector n = m.z(rn(word));
	u64 sum = m.z(rd(word)).element(0, size);
	for (unsigned e = 0; e < (vector_size >> size); ++e)
		if (active(governing, e, size))
			sum = add(f, sum, n.element(e, size));
	commit(m, f);
	Vector result;
	result.set_element(0, size, sum);
	m.set_z(rd(word), result);
}

template<Operation relation, bool with_zero, bool swapped>
void compare_elements(Machine &m, u32 word) noexcept
{
	const unsigned size = size_of(word);
	const u32 governing = m.p(pg(word));
	const Vector n = m.z(rn(word));
	const Vector o = with_zero ? Vector{} : m.z(rm(word));
	Unit f = unit(m, size);
	u32 result = 0;
	for (unsigned e = 0; e < (vector_size >> size); ++e) {
		if (!active(governing, e, size))
			continue;
		const u64 left = n.element(e, size);
		const u64 right = o.element(e, size);
		if ((swapped ? relation(f, right, left) :
			    relation(f, left, right)) != 0U)
			result |= 1U << (e << size);
	}
	commit(m, f);
	m.set_p(word & 15U, result);
}

/* The conversions. The governing element is the wider of the two formats, and
 * a narrower result is zero-extended into it. Unlike FCVT outside SVE they
 * ignore FPCR.AHP. */
template<unsigned from, unsigned to>
void convert_precision(Machine &m, u32 word) noexcept
{
	constexpr unsigned size = std::max(from, to);
	const Vector n = m.z(rn(word));
	each_active(m, word, m.p(pg(word)), size, m.z(rd(word)),
		[&](Unit &f, unsigned e) {
			const auto converted = convert_floating_precision(
				n.element(e, size) & mask(8U << from), 8U << from,
				8U << to, f.fpcr & ~alternative_half);
			f.raised |= converted.exceptions;
			return converted.bits;
		});
}

/* FCVTNT writes the odd narrow elements and FCVTLT reads them. */
template<unsigned from, unsigned to>
void convert_precision_top(Machine &m, u32 word) noexcept
{
	constexpr unsigned size = std::max(from, to);
	const Vector n = m.z(rn(word));
	const Vector d = m.z(rd(word));
	each_active(m, word, m.p(pg(word)), size, d, [&](Unit &f, unsigned e) {
		const u64 source = n.element(e, size) >>
			(from < to ? 8U << from : 0U);
		const auto converted = convert_floating_precision(source,
			8U << from, 8U << to, f.fpcr & ~alternative_half);
		f.raised |= converted.exceptions;
		if constexpr (from < to)
			return converted.bits;
		else
			return (converted.bits << (8U << to)) |
				(d.element(e, size) & mask(8U << to));
	});
}

template<unsigned from, unsigned to>
void convert_from_integer(Machine &m, u32 word) noexcept
{
	constexpr unsigned size = std::max(from, to);
	const Vector n = m.z(rn(word));
	each_active(m, word, m.p(pg(word)), size, m.z(rd(word)),
		[&](Unit &f, unsigned e) {
			const auto converted = convert_integer_to_floating_bits(
				n.element(e, size), 8U << from, 8U << to, 0U,
				bit(word, 16), f.fpcr);
			f.raised |= converted.exceptions;
			return converted.bits;
		});
}

/* A signed result is sign-extended to the element. */
template<unsigned from, unsigned to>
void convert_to_integer(Machine &m, u32 word) noexcept
{
	constexpr unsigned size = std::max(from, to);
	const Vector n = m.z(rn(word));
	const bool is_unsigned = bit(word, 16);
	each_active(m, word, m.p(pg(word)), size, m.z(rd(word)),
		[&](Unit &f, unsigned e) {
			const auto converted = convert_floating_to_integer_bits(
				n.element(e, size) & mask(8U << from), 8U << from,
				8U << to, 0U, is_unsigned,
				FloatingIntegerRounding::zero, f.fpcr);
			f.raised |= converted.exceptions;
			return is_unsigned ? converted.value :
				static_cast<u64>(sx(converted.value, 8U << to));
		});
}

} // namespace uml::cpu::arm64::detail::sm0::floating
