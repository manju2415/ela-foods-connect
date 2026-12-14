import { Link } from "react-router-dom";
import { ChevronRight, Flame, Gift, PartyPopper } from "lucide-react";
import { useUserRole } from "@/hooks/useUserRole";
import { useOfferIndex, useOffersSettings } from "@/hooks/useOffers";
import { audienceMatches, offerRulesText, type ActiveOffer, type OfferKind } from "@/lib/offers";
import { Countdown } from "./Countdown";
import { OfferProductTile } from "./OfferProductTile";

const KIND_STYLE: Record<OfferKind, { title: string; icon: typeof Gift; tone: string }> = {
  deal_of_day: {
    title: "Deal of the Day",
    icon: Flame,
    tone: "border-amber-300 bg-gradient-to-br from-amber-50 to-orange-100 dark:border-amber-800 dark:from-amber-950/40 dark:to-orange-950/30",
  },
  festival: {
    title: "Festival Offers",
    icon: PartyPopper,
    tone: "border-violet-200 bg-gradient-to-br from-violet-50 to-pink-50 dark:border-violet-900 dark:from-violet-950/30 dark:to-pink-950/20",
  },
  cart_unlock: {
    title: "₹9 Deals",
    icon: Gift,
    tone: "border-rose-200 bg-gradient-to-br from-rose-50 to-white dark:border-rose-900 dark:from-rose-950/30 dark:to-background",
  },
};

interface OfferBlockProps {
  offer: ActiveOffer;
  /** Show at most this many products (the rest are on /offers). */
  limit?: number;
  compact?: boolean;
}

/** One live offer: banner, name, description, rules, countdown and its products. */
export function OfferBlock({ offer, limit, compact = false }: OfferBlockProps) {
  const { signedIn, memberPricing } = useOfferIndex();
  const { isMember } = useUserRole();
  const { promo } = useOffersSettings();
  const style = KIND_STYLE[offer.kind];
  const Icon = style.icon;
  const eligible = audienceMatches(offer, signedIn ? isMember : null);
  const items = limit ? offer.items.slice(0, limit) : offer.items;
  const more = limit ? offer.items.length - items.length : 0;

  return (
    <section className={`overflow-hidden rounded-2xl border ${style.tone}`} aria-label={offer.name}>
      {offer.banner_image_url && (
        <img src={offer.banner_image_url} alt="" loading="lazy" className="max-h-56 w-full object-cover" />
      )}
      <div className={compact ? "space-y-3 p-3" : "space-y-4 p-4 sm:p-5"}>
        <div className="flex flex-wrap items-start justify-between gap-2">
          <div className="min-w-0">
            <p className="flex items-center gap-1.5 text-[11px] font-bold uppercase tracking-wide text-muted-foreground">
              <Icon className="h-3.5 w-3.5" /> {style.title}
            </p>
            <h3 className={`${compact ? "text-base" : "text-lg sm:text-xl"} font-bold leading-tight`}>{offer.name}</h3>
            {offer.description && <p className="mt-0.5 text-sm text-muted-foreground">{offer.description}</p>}
          </div>
          <Countdown endsAt={offer.ends_at} className="rounded-full bg-background/80 px-2.5 py-1 text-xs font-semibold shadow-sm" />
        </div>
        <p className="text-xs text-muted-foreground">
          {offerRulesText(offer, promo)}
          {offer.audience !== "all" ? ` · ${offer.audience === "members" ? "Members only" : "Non-members only"}` : ""}
          {offer.sold_out ? " · Sold out" : ""}
        </p>
        <div className={`grid gap-2.5 ${compact ? "grid-cols-2" : "grid-cols-2 sm:grid-cols-3 lg:grid-cols-5"}`}>
          {items.map((item) => (
            <OfferProductTile
              key={item.offer_item_id}
              offer={offer}
              item={item}
              memberPricing={memberPricing}
              signedIn={signedIn}
              eligible={eligible}
              compact={compact}
            />
          ))}
        </div>
        {more > 0 && (
          <Link to="/offers" className="inline-flex items-center gap-0.5 text-sm font-semibold text-primary">
            {more} more <ChevronRight className="h-4 w-4" />
          </Link>
        )}
      </div>
    </section>
  );
}

/**
 * Homepage offers: Deal of the Day first and most prominent, then festival
 * campaigns, then ₹9 deals. Nothing at all while offers are off or none is live.
 */
export function HomepageOffers({ variant = "default" }: { variant?: "default" | "app" }) {
  const { enabled, offers } = useOfferIndex();
  if (!enabled || offers.length === 0) return null;
  const order: OfferKind[] = ["deal_of_day", "festival", "cart_unlock"];
  const sorted = [...offers].sort((a, b) => order.indexOf(a.kind) - order.indexOf(b.kind));
  const app = variant === "app";

  return (
    <section className={app ? "space-y-3 px-4 py-4" : "bg-background py-10 sm:py-12"} aria-label="Offers">
      <div className={app ? "space-y-3" : "container mx-auto space-y-5 px-4"}>
        <div className="flex items-center justify-between gap-3">
          <h2 className={app ? "text-lg font-bold" : "text-2xl font-bold sm:text-3xl"}>Offers for you</h2>
          <Link to="/offers" className="flex shrink-0 items-center gap-0.5 text-sm font-semibold text-primary">
            See all <ChevronRight className="h-4 w-4" />
          </Link>
        </div>
        {sorted.slice(0, 3).map((offer) => (
          <OfferBlock key={offer.id} offer={offer} limit={app ? 4 : 5} compact={app} />
        ))}
      </div>
    </section>
  );
}
