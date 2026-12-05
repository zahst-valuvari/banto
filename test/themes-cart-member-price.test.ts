import { describe, expect, it } from "vitest";
import { cartObject } from "../src/themes/liquid/objects";
import type { CartLine } from "../src/themes/types";

// 会員のカートの会員価格（0099）: 会員の読み取りの経路では price_jpy が会員の単価、regular_price_jpy が通常の価格。
// テーマが「通常価格 → 会員価格」を描けるように、行と variant に regular_price・member_price を渡す（商品の variant と同じ名前）
const line = (price: number, regular?: number): CartLine =>
  ({
    sku: { id: "11111111-1111-4111-8111-111111111111", code: "A-1", name: null, options: {}, price_jpy: price, available: 5, ...(regular !== undefined ? { regular_price_jpy: regular } : {}) },
    product: { id: "p1", slug: "a", name: "商品", brand: "B", tags: [] },
    qty: 2,
    short: false,
  }) as unknown as CartLine;
const u = { shopPath: "", mediaBaseUrl: "" };

describe("カートの会員価格（regular_price・member_price）", () => {
  it("会員価格が効いている行は、通常の価格と会員価格を渡す。合計は会員価格のまま", () => {
    const c = cartObject(u, [line(8900, 10000)]);
    const it0 = c.items[0]!;
    expect(it0.price).toBe(890000);
    expect(it0.regular_price).toBe(1000000);
    expect(it0.member_price).toBe(890000);
    expect(it0.variant.regular_price).toBe(1000000);
    expect(it0.variant.member_price).toBe(890000);
    expect(c.total_price).toBe(1780000);
  });
  it("会員価格が無い行（ゲスト・同じ値段）は member_price が null、regular_price は price", () => {
    for (const l of [line(10000), line(10000, 10000)]) {
      const it0 = cartObject(u, [l]).items[0]!;
      expect(it0.member_price).toBeNull();
      expect(it0.regular_price).toBe(1000000);
      expect(it0.variant.member_price).toBeNull();
    }
  });
});
