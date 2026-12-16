import { Link } from "react-router-dom";
import { Gift, PartyPopper } from "lucide-react";
import { Progress } from "@/components/ui/progress";
import { cn } from "@/lib/utils";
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
  // The "pick your ₹9 deal" state gets the gold highlight so it isn't missed.
  let readyToPick = false;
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
    readyToPick = true;
    promoNote = (
      <div className="flex items-center gap-2.5">
        <span className="flex h-9 w-9 shrink-0 items-center justify-center rounded-full bg-amber-200 text-primary dark:bg-amber-900/60">
          <Gift className="h-5 w-5" aria-hidden="true" />
        </span>
        <p className="flex min-w-0 flex-1 flex-wrap items-center justify-between gap-x-2 text-sm font-bold text-foreground">
          <span>Your cart unlocks a ₹9 deal.</span>
          <Link
            to="/offers"
            onClick={onNavigate}
            className="-mx-2 rounded-md px-2 py-1.5 text-primary underline decoration-2 underline-offset-4 transition-colors hover:bg-primary/10 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-ring"
          >
            Pick one
          </Link>
        </p>
      </div>
    );
  }

  if (!promoNote && savings <= 0) return null;
  return (
    <div
      className={cn(
        "space-y-2 rounded-lg border p-3",
        readyToPick
          ? "rounded-xl border-2 border-amber-400 bg-amber-50 shadow-sm transition-colors hover:border-amber-500 focus-within:border-amber-500 dark:border-amber-600 dark:bg-amber-950/30"
          : "border-rose-200 bg-rose-50/60 dark:border-rose-900/60 dark:bg-rose-950/20",
      )}
    >
      {promoNote}
      {savings > 0 && (
        <p className="text-sm font-semibold text-emerald-700 dark:text-emerald-300">You save {rupees(savings)} with offers</p>
      )}
    </div>
  );
}
