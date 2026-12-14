import { Link } from "react-router-dom";
import { Gift, Info } from "lucide-react";
import Header from "@/components/Header";
import Footer from "@/components/Footer";
import { Button } from "@/components/ui/button";
import { Skeleton } from "@/components/ui/skeleton";
import { OfferBlock } from "@/components/offers/OfferSections";
import { useActiveOffers, useOffersSettings } from "@/hooks/useOffers";
import type { OfferKind } from "@/lib/offers";

const ORDER: OfferKind[] = ["deal_of_day", "festival", "cart_unlock"];

/** /offers: every live offer. Prices are confirmed on the server at checkout. */
const Offers = () => {
  const { offers, isLoading } = useActiveOffers();
  const { promo } = useOffersSettings();
  const sorted = [...offers].sort((a, b) => ORDER.indexOf(a.kind) - ORDER.indexOf(b.kind));
  const hasPromo = offers.some((o) => o.kind === "cart_unlock");

  return (
    <div className="flex min-h-screen flex-col bg-background">
      <Header />
      <main className="container mx-auto flex-1 space-y-6 px-4 py-6 sm:py-8">
        <div>
          <h1 className="flex items-center gap-2 text-2xl font-bold sm:text-3xl">
            <Gift className="h-6 w-6 text-rose-600" /> Offers & Deals
          </h1>
          <p className="text-sm text-muted-foreground sm:text-base">Today's deals, festival prices and ₹9 offers.</p>
        </div>

        {hasPromo && (
          <div className="flex gap-2 rounded-lg border bg-muted/40 p-3 text-sm">
            <Info className="mt-0.5 h-4 w-4 shrink-0 text-muted-foreground" />
            <p>
              <strong>How ₹9 deals work:</strong> add products worth the minimum shown (₹9 items don't count), then add a ₹9
              item. {promo.per_order === 1 ? "One ₹9 item per order" : `${promo.per_order} ₹9 items per order`}
              {", "}
              {promo.per_day === 1 ? "one per customer per day" : `${promo.per_day} per customer per day`}. Coupons apply to
              regular-priced items only. The final price is confirmed at checkout.
            </p>
          </div>
        )}

        {isLoading ? (
          <div className="grid grid-cols-2 gap-3 sm:grid-cols-4">
            {Array.from({ length: 8 }).map((_, i) => <Skeleton key={i} className="aspect-[3/4] rounded-xl" />)}
          </div>
        ) : sorted.length === 0 ? (
          <div className="space-y-4 rounded-xl border py-12 text-center">
            <p className="text-muted-foreground">There are no offers right now. Check back soon.</p>
            <Button asChild variant="outline"><Link to="/products">Browse products</Link></Button>
          </div>
        ) : (
          <div className="space-y-5">
            {sorted.map((offer) => <OfferBlock key={offer.id} offer={offer} />)}
          </div>
        )}
      </main>
      <Footer />
    </div>
  );
};

export default Offers;
