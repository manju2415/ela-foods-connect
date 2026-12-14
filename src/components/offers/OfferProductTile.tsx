import { useState } from "react";
import { Link } from "react-router-dom";
import { Check, LogIn, Plus, Trash2 } from "lucide-react";
import { Button } from "@/components/ui/button";
import { OptimizedImage } from "@/components/ui/optimized-image";
import { useCart } from "@/contexts/CartContext";
import { hapticTap } from "@/lib/haptics";
import { normalPrice, percentOff, type ActiveOffer, type ActiveOfferItem } from "@/lib/offers";

interface OfferProductTileProps {
  offer: ActiveOffer;
  item: ActiveOfferItem;
  memberPricing: boolean;
  signedIn: boolean;
  /** The shopper can use this offer (audience); false shows it greyed with a note. */
  eligible?: boolean;
  compact?: boolean;
}

/**
 * One offer product: offer price, the shopper's normal price struck through,
 * and add / remove. The price shown is a preview; checkout prices it on the
 * server (₹9 items need the cart minimum and the daily limit).
 */
export function OfferProductTile({ offer, item, memberPricing, signedIn, eligible = true, compact = false }: OfferProductTileProps) {
  const { items, addToCart, removeFromCart } = useCart();
  const [busy, setBusy] = useState(false);
  const regular = normalPrice(item, memberPricing);
  const offerPrice = Number(item.offer_price);
  const saves = offerPrice < regular;
  const off = saves ? percentOff(regular, String(offerPrice)) : null;
  const inCart = items.find((c) => c.product_id === item.product_id && (c.variant_id ?? null) === (item.variant_id ?? null));
  const unavailable = offer.sold_out ? "Sold out" : item.in_stock === false ? "Out of stock" : null;

  const add = async () => {
    if (busy || unavailable) return;
    setBusy(true);
    hapticTap();
    try {
      await addToCart(item.product_id, 1, item.variant_id);
    } finally {
      setBusy(false);
    }
  };
  const remove = async () => {
    if (busy || !inCart) return;
    setBusy(true);
    try {
      await removeFromCart(inCart.id);
    } finally {
      setBusy(false);
    }
  };

  return (
    <div className={`flex h-full flex-col overflow-hidden rounded-xl border bg-card ${!eligible || unavailable ? "opacity-70" : ""}`}>
      <Link to={`/product/${item.slug}`} className="relative block" aria-label={`View ${item.product_name}`}>
        <OptimizedImage
          src={item.image || "/placeholder.svg"}
          alt={item.product_name}
          className={`aspect-square w-full object-cover ${unavailable ? "grayscale" : ""}`}
          containerClassName="aspect-square"
          displayWidth={compact ? 200 : 320}
          displayHeight={compact ? 200 : 320}
        />
        {off != null && off > 0 && (
          <span className="absolute left-2 top-2 rounded-full bg-rose-600 px-2 py-0.5 text-[10px] font-bold text-white shadow">{off}% OFF</span>
        )}
      </Link>
      <div className="flex flex-1 flex-col gap-1 p-2.5">
        <Link to={`/product/${item.slug}`} className="line-clamp-2 min-h-[2rem] text-xs font-medium hover:text-primary sm:text-sm">
          {item.product_name}
          {item.variant_label ? <span className="text-muted-foreground"> · {item.variant_label}</span> : null}
        </Link>
        <div className="flex flex-wrap items-baseline gap-x-1.5">
          <span className="text-base font-extrabold text-rose-700 dark:text-rose-300 sm:text-lg">₹{offerPrice.toLocaleString("en-IN")}</span>
          {saves && <span className="text-xs text-muted-foreground line-through">₹{regular.toLocaleString("en-IN")}</span>}
        </div>
        {!signedIn && <p className="text-[11px] text-muted-foreground">Log in to get this price</p>}
        {signedIn && !eligible && (
          <p className="text-[11px] text-muted-foreground">{offer.audience === "members" ? "For members only" : "For non-member customers"}</p>
        )}
        <div className="mt-auto pt-1">
          {!signedIn ? (
            <Button asChild size="sm" variant="outline" className="h-8 w-full text-xs">
              <Link to="/auth"><LogIn className="mr-1 h-3.5 w-3.5" /> Log in</Link>
            </Button>
          ) : unavailable ? (
            <Button size="sm" variant="outline" className="h-8 w-full text-xs" disabled>{unavailable}</Button>
          ) : inCart ? (
            <div className="flex gap-1.5">
              <span className="inline-flex h-8 flex-1 items-center justify-center gap-1 rounded-md bg-emerald-100 text-xs font-semibold text-emerald-800 dark:bg-emerald-900/50 dark:text-emerald-200">
                <Check className="h-3.5 w-3.5" /> In cart
              </span>
              <Button size="icon" variant="outline" className="h-8 w-8 shrink-0" onClick={remove} disabled={busy} aria-label={`Remove ${item.product_name} from cart`}>
                <Trash2 className="h-3.5 w-3.5" />
              </Button>
            </div>
          ) : (
            <Button size="sm" className="h-8 w-full text-xs" onClick={add} disabled={busy || !eligible}>
              <Plus className="mr-1 h-3.5 w-3.5" /> Add
            </Button>
          )}
        </div>
      </div>
    </div>
  );
}
