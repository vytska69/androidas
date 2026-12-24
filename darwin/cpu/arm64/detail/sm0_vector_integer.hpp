// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#include "cpu/arm64/detail/sm0_vector_machine.hpp"

#include <algorithm>
#include <bit>

/* The element operations of the integer SVE and SVE2 words outside streaming
 * mode (sm0_vector.cpp), named after their instructions. */

namespace uml::cpu::arm64::detail::sm0::integer {

[[nodiscard]] constexpr u64 saturate_signed(i128 value, unsigned w) noexcept
{
	const i128 limit = static_cast<i128>(1) << (w - 1U);
	return static_cast<u64>(std::clamp<i128>(value, -limit, limit - 1)) &
		mask(w);
}
[[nodiscard]] constexpr u64 saturate_unsigned(i128 value, unsigned w) noexcept
{
	return static_cast<u64>(std::clamp<i128>(value, 0,
		static_cast<i128>(mask(w))));
}

constexpr u64 add(u64 n, u64 m, unsigned) noexcept { return n + m; }
constexpr u64 sub(u64 n, u64 m, unsigned) noexcept { return n - m; }
constexpr u64 mul(u64 n, u64 m, unsigned) noexcept { return n * m; }
constexpr u64 and_(u64 n, u64 m, unsigned) noexcept { return n & m; }
constexpr u64 orr(u64 n, u64 m, unsigned) noexcept { return n | m; }
constexpr u64 eor(u64 n, u64 m, unsigned) noexcept { return n ^ m; }
constexpr u64 bic(u64 n, u64 m, unsigned) noexcept { return n & ~m; }

/* The operation with its operands exchanged: the "reversed" forms. */
template<Binary operation>
constexpr u64 reversed(u64 n, u64 m, unsigned w) noexcept
{
	return operation(m, n, w);
}

constexpr u64 smax(u64 n, u64 m, unsigned w) noexcept
{
	return sx(n, w) > sx(m, w) ? n : m;
}
constexpr u64 smin(u64 n, u64 m, unsigned w) noexcept
{
	return sx(n, w) < sx(m, w) ? n : m;
}
constexpr u64 umax(u64 n, u64 m, unsigned) noexcept { return n > m ? n : m; }
constexpr u64 umin(u64 n, u64 m, unsigned) noexcept { return n < m ? n : m; }
constexpr u64 sabd(u64 n, u64 m, unsigned w) noexcept
{
	return sx(n, w) > sx(m, w) ? n - m : m - n;
}
constexpr u64 uabd(u64 n, u64 m, unsigned) noexcept
{
	return n > m ? n - m : m - n;
}
constexpr u64 smulh(u64 n, u64 m, unsigned w) noexcept
{
	return static_cast<u64>(
		(static_cast<i128>(sx(n, w)) * sx(m, w)) >> w);
}
constexpr u64 umulh(u64 n, u64 m, unsigned w) noexcept
{
	return static_cast<u64>((static_cast<u128>(n) * m) >> w);
}
constexpr u64 sdiv(u64 n, u64 m, unsigned w) noexcept
{
	const i64 dividend = sx(n, w);
	const i64 divisor = sx(m, w);
	if (divisor == 0)
		return 0;
	return divisor == -1 ? u64{0} - n :
		static_cast<u64>(dividend / divisor);
}
constexpr u64 udiv(u64 n, u64 m, unsigned) noexcept
{
	return m == 0U ? 0U : n / m;
}

constexpr u64 asr(u64 n, u64 m, unsigned w) noexcept
{
	return static_cast<u64>(sx(n, w) >> std::min<u64>(m, w - 1U));
}
constexpr u64 lsr(u64 n, u64 m, unsigned w) noexcept
{
	return m >= w ? 0U : n >> m;
}
constexpr u64 lsl(u64 n, u64 m, unsigned w) noexcept
{
	return m >= w ? 0U : n << m;
}
/* ASRD: a signed division by a power of two, rounding toward zero. */
constexpr u64 asrd(u64 n, u64 m, unsigned w) noexcept
{
	i128 value = sx(n, w);
	if (value < 0)
		value += (static_cast<i128>(1) << m) - 1;
	return static_cast<u64>(value >> m);
}

/* `value` shifted by the signed `shift`: left, or right with rounding when
 * `rounding` asks for it. A shift that moves every bit out keeps only the
 * sign and whether the value was zero, which is all a saturation needs. */
constexpr i128 shifted(i128 value, i64 shift, unsigned w,
	bool rounding) noexcept
{
	if (shift >= 0) {
		if (shift >= static_cast<i64>(w))
			return value == 0 ? static_cast<i128>(0) :
				value < 0 ? -(static_cast<i128>(1) << 100) :
					static_cast<i128>(1) << 100;
		return static_cast<i128>(static_cast<u128>(value) <<
			static_cast<unsigned>(shift));
	}
	const i64 most = static_cast<i64>(w) + 1;
	const auto right = static_cast<unsigned>(shift < -most ? most : -shift);
	if (rounding)
		value += static_cast<i128>(1) << (right - 1U);
	return value >> right;
}
template<bool is_signed, bool rounding, bool saturating>
constexpr u64 shift_by_element(u64 n, u64 m, unsigned w) noexcept
{
	const i64 shift = sx(m, w);
	const i128 value = is_signed ? static_cast<i128>(sx(n, w)) :
		static_cast<i128>(n);
	if (!saturating && shift >= static_cast<i64>(w))
		return 0;
	const i128 result = shifted(value, shift, w, rounding);
	if (!saturating)
		return static_cast<u64>(result);
	return is_signed ? saturate_signed(result, w) :
		saturate_unsigned(result, w);
}
/* The rounding and saturating shifts by an immediate. */
constexpr u64 srshr(u64 n, u64 m, unsigned w) noexcept
{
	return static_cast<u64>((static_cast<i128>(sx(n, w)) +
		(static_cast<i128>(1) << (m - 1U))) >> m);
}
constexpr u64 urshr(u64 n, u64 m, unsigned) noexcept
{
	return static_cast<u64>((static_cast<u128>(n) +
		(static_cast<u128>(1) << (m - 1U))) >> m);
}
constexpr u64 sqshl(u64 n, u64 m, unsigned w) noexcept
{
	return saturate_signed(static_cast<i128>(
		static_cast<u128>(static_cast<i128>(sx(n, w))) << m), w);
}
constexpr u64 uqshl(u64 n, u64 m, unsigned w) noexcept
{
	return saturate_unsigned(static_cast<i128>(n) << m, w);
}
constexpr u64 sqshlu(u64 n, u64 m, unsigned w) noexcept
{
	return saturate_unsigned(static_cast<i128>(
		static_cast<u128>(static_cast<i128>(sx(n, w))) << m), w);
}

constexpr u64 sqadd(u64 n, u64 m, unsigned w) noexcept
{
	return saturate_signed(static_cast<i128>(sx(n, w)) + sx(m, w), w);
}
constexpr u64 sqsub(u64 n, u64 m, unsigned w) noexcept
{
	return saturate_signed(static_cast<i128>(sx(n, w)) - sx(m, w), w);
}
constexpr u64 uqadd(u64 n, u64 m, unsigned w) noexcept
{
	return saturate_unsigned(static_cast<i128>(n) + m, w);
}
constexpr u64 uqsub(u64 n, u64 m, unsigned) noexcept
{
	return n > m ? n - m : 0U;
}
constexpr u64 suqadd(u64 n, u64 m, unsigned w) noexcept
{
	return saturate_signed(static_cast<i128>(sx(n, w)) + m, w);
}
constexpr u64 sqsub_unsigned(u64 n, u64 m, unsigned w) noexcept
{
	return saturate_signed(static_cast<i128>(sx(n, w)) - m, w);
}
constexpr u64 usqadd(u64 n, u64 m, unsigned w) noexcept
{
	return saturate_unsigned(static_cast<i128>(n) + sx(m, w), w);
}
template<bool is_signed, bool subtract, bool rounding>
constexpr u64 halving(u64 n, u64 m, unsigned w) noexcept
{
	const i128 a = is_signed ? static_cast<i128>(sx(n, w)) :
		static_cast<i128>(n);
	const i128 b = is_signed ? static_cast<i128>(sx(m, w)) :
		static_cast<i128>(m);
	return static_cast<u64>(
		((subtract ? a - b : a + b) + (rounding ? 1 : 0)) >> 1);
}

constexpr u64 sqdmulh(u64 n, u64 m, unsigned w) noexcept
{
	return saturate_signed((static_cast<i128>(sx(n, w)) * sx(m, w)) >>
		(w - 1U), w);
}
constexpr u64 sqrdmulh(u64 n, u64 m, unsigned w) noexcept
{
	return saturate_signed((static_cast<i128>(sx(n, w)) * sx(m, w) +
		(static_cast<i128>(1) << (w - 2U))) >> (w - 1U), w);
}
/* SQRDMLAH and SQRDMLSH. Everything is halved, which loses nothing and keeps
 * 64-bit elements within 128 bits. */
template<bool subtract>
constexpr u64 sqrdmla(u64 d, u64 n, u64 m, unsigned w) noexcept
{
	const i128 product = static_cast<i128>(sx(n, w)) * sx(m, w);
	const i128 sum = static_cast<i128>(sx(d, w)) *
		(static_cast<i128>(1) << (w - 1U)) +
		(static_cast<i128>(1) << (w - 2U));
	return saturate_signed((subtract ? sum - product : sum + product) >>
		(w - 1U), w);
}
constexpr u64 pmul(u64 n, u64 m, unsigned w) noexcept
{
	u64 result = 0;
	for (unsigned i = 0; i < w; ++i)
		if (((m >> i) & 1U) != 0U)
			result ^= n << i;
	return result;
}

constexpr u64 mla(u64 d, u64 n, u64 m, unsigned) noexcept { return d + n * m; }
constexpr u64 mls(u64 d, u64 n, u64 m, unsigned) noexcept { return d - n * m; }
/* d plus the result of a binary operation: the accumulating forms. */
template<Binary operation>
constexpr u64 accumulate(u64 d, u64 n, u64 m, unsigned w) noexcept
{
	return d + operation(n, m, w);
}
constexpr u64 eor3(u64 d, u64 n, u64 m, unsigned) noexcept { return d ^ n ^ m; }
constexpr u64 bcax(u64 d, u64 n, u64 m, unsigned) noexcept
{
	return d ^ (n & ~m);
}
constexpr u64 bsl(u64 d, u64 n, u64 m, unsigned) noexcept
{
	return (d & m) | (n & ~m);
}
constexpr u64 bsl1n(u64 d, u64 n, u64 m, unsigned) noexcept
{
	return (~d & m) | (n & ~m);
}
constexpr u64 bsl2n(u64 d, u64 n, u64 m, unsigned) noexcept
{
	return (d & m) | (~n & ~m);
}
constexpr u64 nbsl(u64 d, u64 n, u64 m, unsigned) noexcept
{
	return ~((d & m) | (n & ~m));
}
constexpr u64 sri(u64 d, u64 n, u64 m, unsigned w) noexcept
{
	return m >= w ? d : (d & ~(mask(w) >> m)) | (n >> m);
}
constexpr u64 sli(u64 d, u64 n, u64 m, unsigned) noexcept
{
	return (d & mask(static_cast<unsigned>(m))) | (n << m);
}

constexpr u64 abs(u64 n, unsigned w) noexcept
{
	return sx(n, w) < 0 ? u64{0} - n : n;
}
constexpr u64 neg(u64 n, unsigned) noexcept { return u64{0} - n; }
constexpr u64 not_(u64 n, unsigned) noexcept { return ~n; }
constexpr u64 cnot(u64 n, unsigned) noexcept { return n == 0U ? 1U : 0U; }
constexpr u64 fabs(u64 n, unsigned w) noexcept { return n & mask(w - 1U); }
constexpr u64 fneg(u64 n, unsigned w) noexcept
{
	return n ^ (u64{1} << (w - 1U));
}
constexpr u64 clz(u64 n, unsigned w) noexcept
{
	return w - static_cast<unsigned>(std::bit_width(n));
}
constexpr u64 cls(u64 n, unsigned w) noexcept
{
	return clz((n ^ (n << 1)) & mask(w) & ~u64{1}, w) -
		(((n ^ (n << 1)) & mask(w) & ~u64{1}) == 0U ? 1U : 0U);
}
constexpr u64 cnt(u64 n, unsigned) noexcept
{
	return static_cast<unsigned>(std::popcount(n));
}
template<unsigned from>
constexpr u64 sign_extend(u64 n, unsigned) noexcept
{
	return static_cast<u64>(sx(n, from));
}
template<unsigned from>
constexpr u64 zero_extend(u64 n, unsigned) noexcept { return n & mask(from); }
constexpr u64 sqabs(u64 n, unsigned w) noexcept
{
	const i128 value = sx(n, w);
	return saturate_signed(value < 0 ? -value : value, w);
}
constexpr u64 sqneg(u64 n, unsigned w) noexcept
{
	return saturate_signed(-static_cast<i128>(sx(n, w)), w);
}
/* The `chunk`-bit pieces of the element in reverse order: REVB, REVH, REVW
 * and, for single bits, RBIT. */
template<unsigned chunk>
constexpr u64 reverse(u64 n, unsigned w) noexcept
{
	u64 result = 0;
	for (unsigned i = 0; i < w; i += chunk)
		result |= ((n >> i) & mask(chunk)) << (w - chunk - i);
	return result;
}

constexpr u64 bext(u64 n, u64 m, unsigned w) noexcept
{
	u64 result = 0;
	for (unsigned i = 0, k = 0; i < w; ++i)
		if (((m >> i) & 1U) != 0U)
			result |= ((n >> i) & 1U) << k++;
	return result;
}
constexpr u64 bdep(u64 n, u64 m, unsigned w) noexcept
{
	u64 result = 0;
	for (unsigned i = 0, k = 0; i < w; ++i)
		if (((m >> i) & 1U) != 0U)
			result |= ((n >> k++) & 1U) << i;
	return result;
}
constexpr u64 bgrp(u64 n, u64 m, unsigned w) noexcept
{
	const auto count = static_cast<unsigned>(std::popcount(m));
	return bext(n, m, w) |
		(count >= w ? 0U : bext(n, ~m & mask(w), w) << count);
}

/* The widening operations: `w` is the width of the result, and the operands
 * arrive as narrow elements of half of it. */
template<bool is_signed>
constexpr u64 widen(u64 value, unsigned w) noexcept
{
	return is_signed ? static_cast<u64>(sx(value, w / 2U)) : value;
}
template<Binary operation, bool is_signed>
constexpr u64 widened(u64 n, u64 m, unsigned w) noexcept
{
	return operation(widen<is_signed>(n, w) & mask(w),
		widen<is_signed>(m, w) & mask(w), w);
}
constexpr u64 sqdmull(u64 n, u64 m, unsigned w) noexcept
{
	return saturate_signed(2 * static_cast<i128>(sx(n, w / 2U)) *
		sx(m, w / 2U), w);
}
constexpr u64 pmull(u64 n, u64 m, unsigned w) noexcept
{
	return pmul(n, m, w / 2U);
}
template<bool is_signed>
constexpr u64 mlal(u64 d, u64 n, u64 m, unsigned w) noexcept
{
	return d + widen<is_signed>(n, w) * widen<is_signed>(m, w);
}
template<bool is_signed>
constexpr u64 mlsl(u64 d, u64 n, u64 m, unsigned w) noexcept
{
	return d - widen<is_signed>(n, w) * widen<is_signed>(m, w);
}
template<bool subtract>
constexpr u64 sqdmlal(u64 d, u64 n, u64 m, unsigned w) noexcept
{
	const u64 product = sqdmull(n, m, w);
	return subtract ? sqsub(d, product, w) : sqadd(d, product, w);
}

/* UnsignedRecipEstimate() and UnsignedRSqrtEstimate(), and the estimates the
 * floating-point forms share with them: `a` is the 9-bit scaled operand. */
constexpr unsigned reciprocal_estimate(unsigned a) noexcept
{
	const unsigned b = (1U << 19) / (2U * a + 1U);
	return (b + 1U) / 2U;
}
constexpr unsigned reciprocal_root_estimate(unsigned a) noexcept
{
	a = a < 256U ? 2U * a + 1U : 2U * ((a >> 1U) << 1U) + 2U;
	unsigned b = 512U;
	while (static_cast<u64>(a) * (b + 1U) * (b + 1U) < (u64{1} << 28))
		++b;
	return (b + 1U) / 2U;
}
constexpr u64 urecpe(u64 n, unsigned) noexcept
{
	return (n >> 31) == 0U ? mask(32) :
		static_cast<u64>(reciprocal_estimate(
			static_cast<unsigned>(n >> 23))) << 23;
}
constexpr u64 ursqrte(u64 n, unsigned) noexcept
{
	return (n >> 30) == 0U ? mask(32) :
		static_cast<u64>(reciprocal_root_estimate(
			static_cast<unsigned>(n >> 23))) << 23;
}

/* The comparisons, as a truth value. */
constexpr u64 eq(u64 n, u64 m, unsigned) noexcept { return n == m; }
constexpr u64 ne(u64 n, u64 m, unsigned) noexcept { return n != m; }
constexpr u64 ge(u64 n, u64 m, unsigned w) noexcept
{
	return sx(n, w) >= sx(m, w);
}
constexpr u64 gt(u64 n, u64 m, unsigned w) noexcept
{
	return sx(n, w) > sx(m, w);
}
constexpr u64 le(u64 n, u64 m, unsigned w) noexcept { return ge(m, n, w); }
constexpr u64 lt(u64 n, u64 m, unsigned w) noexcept { return gt(m, n, w); }
constexpr u64 hs(u64 n, u64 m, unsigned) noexcept { return n >= m; }
constexpr u64 hi(u64 n, u64 m, unsigned) noexcept { return n > m; }
constexpr u64 ls(u64 n, u64 m, unsigned) noexcept { return n <= m; }
constexpr u64 lo(u64 n, u64 m, unsigned) noexcept { return n < m; }

} // namespace uml::cpu::arm64::detail::sm0::integer
