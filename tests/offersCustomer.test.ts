// Offers customer display helpers (Stage C). Display only: the server prices
// every order. Run: npx -y deno test --allow-read tests/
import { assert, assertEquals, assertFalse } from "jsr:@std/assert@1";
import {
  audienceMatches,
  countdownText,
  emptyOfferForm,
  indexOffers,
  lineTotal,
  normalPrice,
  offerBadgeText,
  offerRulesText,
  offerUnitsByLine,
  regularSubtotal,
  toSavePayload,
  validateOfferForm,
  type ActiveOffer,
  type OfferLine,
} from "../src/lib/offers.ts";

const item = (over: Partial<ActiveOffer["items"][number]> = {}) => ({
  offer_item_id: "i1", product_id: "salt", variant_id: null, offer_price: 9, product_name: "Salt", slug: "salt",
  image: null, variant_label: null, price: 30, member_price: 28, in_stock: true, ...over,
});
const offer = (over: Partial<ActiveOffer> = {}): ActiveOffer => ({
  id: "o1", kind: "cart_unlock", name: "₹9 deals", description: null, starts_at: "2026-12-01T00:00:00Z", ends_at: null,
  min_cart_value: 250, max_units_per_order: 1, audience: "all", items: [item()], ...over,
});

Deno.test("normal price: member price for members / registration off, MRP otherwise", () => {
  assertEquals(normalPrice(item(), true), 28);
  assertEquals(normalPrice(item(), false), 30);
  assertEquals(normalPrice(item({ member_price: null }), true), 30);
});

Deno.test("audience: everyone; members / non-members; guests see all (with a login prompt)", () => {
  assert(audienceMatches({ audience: "all" }, false));
  assert(audienceMatches({ audience: "members" }, true));
  assertFalse(audienceMatches({ audience: "members" }, false));
  assertFalse(audienceMatches({ audience: "non_members" }, true));
  assert(audienceMatches({ audience: "members" }, null));
});

Deno.test("index: best saving first, never an offer that isn't cheaper, per option", () => {
  const festival = offer({ id: "o2", kind: "festival", name: "Diwali", min_cart_value: null, items: [item({ offer_item_id: "i2", offer_price: 20 })] });
  const dearer = offer({ id: "o3", kind: "deal_of_day", name: "Deal", min_cart_value: null, items: [item({ offer_item_id: "i3", offer_price: 29 })] });
  const variantOnly = offer({ id: "o4", kind: "festival", name: "Atta", min_cart_value: null,
    items: [item({ offer_item_id: "i4", product_id: "atta", variant_id: "5kg", price: 270, member_price: 250, offer_price: 230 })] });
  const idx = indexOffers([festival, offer(), dearer, variantOnly], true, true);
  assertEquals(idx.forItem("salt").map((e) => e.offer.id), ["o1", "o2"]); // 29 is not below the member price 28
  assertEquals(idx.forItem("atta").length, 0);
  assertEquals(idx.forItem("atta", "5kg")[0].offer.id, "o4");
  assertEquals(idx.forProduct("atta")[0].offer.id, "o4");
  // Non-member pays 30: the ₹29 deal now counts.
  assertEquals(indexOffers([dearer], false, false).forItem("salt").length, 1);
  // Members-only offer hidden from a signed-in non-member.
  assertEquals(indexOffers([offer({ audience: "members" })], false, false).forItem("salt").length, 0);
});

Deno.test("badge and rules text", () => {
  assertEquals(offerBadgeText({ offer: offer(), item: item() }), "₹9 on ₹250+ carts");
  assertEquals(offerBadgeText({ offer: offer({ kind: "deal_of_day" }), item: item({ offer_price: 140 }) }), "Deal ₹140");
  assertEquals(offerBadgeText({ offer: offer({ kind: "festival" }), item: item({ offer_price: 150 }) }), "Offer ₹150");
  assertEquals(offerRulesText(offer()), "Add ₹250 of other products to unlock · 1 ₹9 item per order · 1 per customer per day");
  assertEquals(offerRulesText(offer({ kind: "festival", max_units_per_order: 3, max_units_per_customer: 2, customer_limit_period: "day" })),
    "Up to 3 per order at this price · 2 per customer per day");
});

Deno.test("countdown: hours/minutes/seconds, days, gone once ended or no end", () => {
  const now = Date.parse("2026-12-14T10:00:00Z");
  assertEquals(countdownText("2026-12-14T12:05:09Z", now), "2h 05m 09s");
  assertEquals(countdownText("2026-12-17T14:00:00Z", now), "3d 4h");
  assertEquals(countdownText("2026-12-14T10:00:00Z", now), null);
  assertEquals(countdownText(null, now), null);
});

Deno.test("line totals and regular subtotal from server offer lines", () => {
  const lines: OfferLine[] = [{ line: 2, product_id: "salt", variant_id: null, offer_id: "o1", offer_item_id: "i1", kind: "cart_unlock", units: 1, unit_price: 9, regular_price: 30 }];
  const byLine = offerUnitsByLine(lines);
  assertEquals(byLine.get(2)?.length, 1);
  assertEquals(byLine.get(1), undefined);
  assertEquals(lineTotal(3, 30, byLine.get(2)), 69); // 9 + 2 x 30
  assertEquals(lineTotal(2, 30, undefined), 60);
  assertEquals(regularSubtotal(369, lines), 360);
  assertEquals(regularSubtotal(300, undefined), 300);
});

Deno.test("banner: optional, https only, sent with the offer (null when empty)", () => {
  const form = { ...emptyOfferForm("festival"), name: "Diwali", ends_at: "2099-01-01T00:00" };
  assertEquals(toSavePayload(form).p_offer.banner_image_url, null);
  assertEquals(validateOfferForm({ ...form, banner_image_url: "http://x/y.png" }).banner_image_url !== undefined, true);
  assertEquals(validateOfferForm({ ...form, banner_image_url: "https://x.supabase.co/a.png" }).banner_image_url, undefined);
  assertEquals(toSavePayload({ ...form, banner_image_url: " https://x.supabase.co/a.png " }).p_offer.banner_image_url, "https://x.supabase.co/a.png");
});
