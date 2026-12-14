import { Link } from "react-router-dom";
import { Gift, PartyPopper, Sparkles } from "lucide-react";
import { Progress } from "@/components/ui/progress";
import type { CartOfferPreview } from "@/lib/offers";

interface CartOfferProgressProps {
  preview: CartOfferPreview | undefined;
  /** Called when the shopper follows a link (e.g. to close the cart sheet). */
  onNavigate?: () => void;
}

const rupees = (n: number) => `₹${Number(n).toLocaleString("en-IN", { maximumFractionDigits: 2 })}`;

/**
 * ₹9 progress and offer savings for the signed-in shopper's cart, from the
 * server's get_cart_offer_preview. Renders nothing while offers are off.
 */
export function CartOfferProgress({ preview, onNavigate }: CartOfferProgressProps) {
  if (!preview?.enabled || !preview.signed_in || preview.error) return null;
  const unlocks = preview.unlocks ?? [];
  const savings = Number(preview.savings ?? 0);
  const promo = preview.promo;
  const usedUp = !!promo && promo.used_today >= promo.per_day;
  const unlocked = unlocks.find((u) => u.unlocked);
  const next = unlocks.find((u) => !u.unlocked);

  let promoNote: JSX.Element | null = null;
  if (unlocked) {
    promoNote = (
      <p className="flex items-center gap-1.5 text-sm font-medium text-emerald-700 dark:text-emerald-300">
        <PartyPopper className="h-4 w-4 shrink-0" /> ₹9 deal applied to your cart
      </p>
    );
  } else if (next && usedUp) {
    promoNote = (
      <p className="text-sm text-muted-foreground">
        You've used today's ₹9 deal. Come back tomorrow for another one.
      </p>
    );
  } else if (next && Number(next.shortfall) > 0) {
    const pct = Math.min(100, Math.max(0, (Number(next.qualifying_total) / Number(next.min_cart_value)) * 100));
    promoNote = (
      <div className="space-y-1.5">
        <p className="flex items-center gap-1.5 text-sm">
          <Gift className="h-4 w-4 shrink-0 text-rose-600" />
          <span>
            Add <strong>{rupees(Number(next.shortfall))}</strong> more of other products to unlock ₹9 deals
          </span>
        </p>
        <Progress value={pct} className="h-2" aria-label={`${Math.round(pct)}% of ${rupees(Number(next.min_cart_value))}`} />
        <p className="text-[11px] text-muted-foreground">
          ₹9 items don't count toward the {rupees(Number(next.min_cart_value))}.
        </p>
      </div>
    );
  } else if (next) {
    promoNote = (
      <p className="flex flex-wrap items-center gap-1.5 text-sm">
        <Sparkles className="h-4 w-4 shrink-0 text-rose-600" />
        <span>Your cart unlocks a ₹9 deal.</span>
        <Link to="/offers" onClick={onNavigate} className="font-semibold text-primary underline-offset-2 hover:underline">
          Pick one
        </Link>
      </p>
    );
  }

  if (!promoNote && savings <= 0) return null;
  return (
    <div className="space-y-2 rounded-lg border border-rose-200 bg-rose-50/60 p-3 dark:border-rose-900/60 dark:bg-rose-950/20">
      {promoNote}
      {savings > 0 && (
        <p className="text-sm font-semibold text-emerald-700 dark:text-emerald-300">You save {rupees(savings)} with offers</p>
      )}
    </div>
  );
}
