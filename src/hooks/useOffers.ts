import { useMemo } from "react";
import { useQuery } from "@tanstack/react-query";
import { supabase } from "@/integrations/supabase/client";
import { useAuth } from "@/contexts/AuthContext";
import { useUserRole } from "@/hooks/useUserRole";
import { useMemberPricing } from "@/hooks/useMemberPricing";
import { indexOffers, type ActiveOffer, type CartOfferPreview } from "@/lib/offers";

export interface OffersSettings {
  enabled: boolean;
  promo: { per_order: number; per_day: number };
}

const limit = (v: unknown) => (typeof v === "number" && Number.isInteger(v) && v >= 0 ? v : 1);

/**
 * The offers master switch (platform_settings.offers_settings). Off when the
 * row is missing or unreadable, so the shop behaves exactly as before.
 */
export function useOffersSettings() {
  const { data } = useQuery({
    queryKey: ["offers-settings"],
    queryFn: async (): Promise<OffersSettings> => {
      const { data, error } = await supabase.from("platform_settings").select("value").eq("key", "offers_settings").maybeSingle();
      if (error) return { enabled: false, promo: { per_order: 1, per_day: 1 } };
      const v = (data?.value ?? {}) as { enabled?: unknown; promo_max_per_order?: unknown; promo_max_per_customer_per_day?: unknown };
      return { enabled: v.enabled === true, promo: { per_order: limit(v.promo_max_per_order), per_day: limit(v.promo_max_per_customer_per_day) } };
    },
    staleTime: 5 * 60 * 1000,
  });
  return data ?? { enabled: false, promo: { per_order: 1, per_day: 1 } };
}

/** Live offers ([] while the switch is off). Refreshed every minute so ended offers disappear. */
export function useActiveOffers() {
  const { enabled } = useOffersSettings();
  const query = useQuery({
    queryKey: ["active-offers"],
    queryFn: async (): Promise<ActiveOffer[]> => {
      const { data, error } = await supabase.rpc("get_active_offers");
      if (error) throw error;
      return Array.isArray(data) ? (data as unknown as ActiveOffer[]) : [];
    },
    enabled,
    staleTime: 60 * 1000,
    refetchInterval: enabled ? 60 * 1000 : false,
  });
  const now = Date.now();
  // Drop offers that ended since the last refresh.
  const offers = useMemo(
    () => (enabled ? (query.data ?? []).filter((o) => !o.ends_at || new Date(o.ends_at).getTime() > now) : []),
    // eslint-disable-next-line react-hooks/exhaustive-deps
    [enabled, query.data, Math.floor(now / 30000)],
  );
  return { enabled, offers, isLoading: enabled && query.isLoading };
}

/** Live offers indexed by product for badges, for the current shopper. */
export function useOfferIndex() {
  const { user } = useAuth();
  const { isMember } = useUserRole();
  const memberPricing = useMemberPricing();
  const { enabled, offers } = useActiveOffers();
  const index = useMemo(() => indexOffers(offers, memberPricing, user ? isMember : null), [offers, memberPricing, user, isMember]);
  return { enabled, offers, index, signedIn: !!user, memberPricing };
}

export interface CartLineInput {
  product_id: string;
  variant_id?: string | null;
  quantity: number;
}

/**
 * The signed-in shopper's cart priced by the server (get_cart_offer_preview):
 * which units get an offer price, savings and ₹9 progress. Display only;
 * checkout re-prices everything on the server.
 */
export function useCartOfferPreview(items: CartLineInput[]) {
  const { user } = useAuth();
  const { enabled } = useOffersSettings();
  const payload = items.map((i) => ({ product_id: i.product_id, variant_id: i.variant_id ?? null, quantity: i.quantity }));
  return useQuery({
    queryKey: ["cart-offer-preview", user?.id ?? null, JSON.stringify(payload)],
    queryFn: async (): Promise<CartOfferPreview> => {
      const { data, error } = await (supabase as any).rpc("get_cart_offer_preview", { p_items: payload });
      if (error) throw error;
      return (data ?? { enabled: false }) as unknown as CartOfferPreview;
    },
    enabled: enabled && !!user && payload.length > 0,
    staleTime: 15 * 1000,
    placeholderData: (prev) => prev,
  });
}
