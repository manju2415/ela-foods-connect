import { Link } from "react-router-dom";
import { Tag } from "lucide-react";
import { useOfferIndex, useOffersSettings } from "@/hooks/useOffers";
import { KIND_BADGE, normalPrice, offerRulesText } from "@/lib/offers";
import { Countdown } from "./Countdown";

/**
 * Offer details on the product page for the chosen product/option. Nothing
 * while offers are off or none applies. The price is confirmed at checkout.
 */
export function ProductOfferNote({ productId, variantId }: { productId: string; variantId: string | null }) {
  const { enabled, index, signedIn, memberPricing } = useOfferIndex();
  const { promo } = useOffersSettings();
  if (!enabled) return null;
  const list = index.forItem(productId, variantId);
  if (list.length === 0) return null;
  return (
    <div className="space-y-2">
      {list.map(({ offer, item }) => (
        <div key={item.offer_item_id} className="rounded-lg border border-rose-200 bg-rose-50 p-3 dark:border-rose-900 dark:bg-rose-950/30">
          <div className="flex flex-wrap items-center justify-between gap-2">
            <p className="flex items-center gap-1.5 text-sm font-semibold text-rose-700 dark:text-rose-300">
              <Tag className="h-4 w-4" /> {KIND_BADGE[offer.kind]}: ₹{Number(item.offer_price).toLocaleString("en-IN")}
              <span className="font-normal text-muted-foreground line-through">₹{normalPrice(item, memberPricing).toLocaleString("en-IN")}</span>
            </p>
            <Countdown endsAt={offer.ends_at} className="text-xs font-medium text-muted-foreground" />
          </div>
          <p className="mt-1 text-xs text-muted-foreground">
            {offer.name} · {offerRulesText(offer, promo)}
            {offer.sold_out ? " · Sold out" : ""}
          </p>
          {!signedIn && (
            <p className="mt-1 text-xs">
              <Link to="/auth" className="font-semibold text-primary hover:underline">Log in</Link> to get this price.
            </p>
          )}
        </div>
      ))}
    </div>
  );
}
