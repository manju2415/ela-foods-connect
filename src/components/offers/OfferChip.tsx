import { Tag } from "lucide-react";
import { useOfferIndex } from "@/hooks/useOffers";
import { offerBadgeText } from "@/lib/offers";

interface OfferChipProps {
  productId: string;
  /** The chosen option, if the card shows one; otherwise any option of the product counts. */
  variantId?: string | null;
  byOption?: boolean;
  className?: string;
}

/** Small "₹9 on ₹250+ carts" / "Deal ₹140" chip. Nothing while offers are off. */
export function OfferChip({ productId, variantId = null, byOption = false, className = "" }: OfferChipProps) {
  const { enabled, index } = useOfferIndex();
  if (!enabled) return null;
  const best = (byOption ? index.forItem(productId, variantId) : index.forProduct(productId))[0];
  if (!best) return null;
  return (
    <span
      className={`inline-flex items-center gap-0.5 rounded-full bg-rose-100 px-1.5 py-0.5 text-[9px] font-semibold text-rose-700 dark:bg-rose-900/40 dark:text-rose-200 ${className}`}
      title={best.offer.name}
    >
      <Tag className="h-2.5 w-2.5" />
      {offerBadgeText(best)}
    </span>
  );
}
