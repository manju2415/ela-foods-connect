import { useMemo, useState } from "react";
import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query";
import { BarChart3, CalendarClock, Gift, Info, Pencil, Plus, Power, Trash2 } from "lucide-react";
import { toast } from "sonner";
import { supabase } from "@/integrations/supabase/client";
import { AdminLayout } from "@/components/admin/AdminLayout";
import { OfferDialog, type CatalogProduct, type CatalogVariant } from "@/components/admin/offers/OfferDialog";
import {
  AlertDialog, AlertDialogAction, AlertDialogCancel, AlertDialogContent,
  AlertDialogDescription, AlertDialogFooter, AlertDialogHeader, AlertDialogTitle,
} from "@/components/ui/alert-dialog";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { Card, CardContent } from "@/components/ui/card";
import { Switch } from "@/components/ui/switch";
import { Tabs, TabsContent, TabsList, TabsTrigger } from "@/components/ui/tabs";
import {
  AUDIENCE_LABELS,
  emptyOfferForm,
  formatIst,
  isoToIstInput,
  KIND_CONFIG,
  limitsSummary,
  OFFER_KINDS,
  offerStatus,
  STATUS_LABELS,
  toSavePayload,
  type OfferForm,
  type OfferItemRow,
  type OfferKind,
  type OfferRow,
  type OfferStatus,
} from "@/lib/offers";

const OFFERS_KEY = ["admin-offers"] as const;

interface OfferStats {
  offer_id: string;
  orders: number;
  customers: number;
  units: number;
  revenue: number;
  savings: number;
  units_today: number;
  held_units: number;
}

const inr = (n: number) => `₹${Number(n).toLocaleString("en-IN", { maximumFractionDigits: 0 })}`;
const PAGE = 1000;

const statusTone: Record<OfferStatus, string> = {
  live: "bg-green-100 text-green-800 dark:bg-green-900 dark:text-green-200",
  scheduled: "bg-blue-100 text-blue-800 dark:bg-blue-900 dark:text-blue-200",
  ended: "bg-gray-100 text-gray-700 dark:bg-gray-800 dark:text-gray-300",
  off: "bg-gray-100 text-gray-700 dark:bg-gray-800 dark:text-gray-300",
};

/** Database messages -> plain words for the admin. */
function friendlyError(message: string): string {
  const m = message.toLowerCase();
  if (m.includes("offers_window_valid")) return "The end must be after the start.";
  if (m.includes("offers_end_required")) return "Choose when the offer ends.";
  if (m.includes("offers_min_cart_value")) return "Enter the minimum cart amount.";
  if (m.includes("offer_price_check")) return "Each offer price must be above ₹0.";
  if (m.includes("offer_items_once")) return "The same product is listed twice.";
  if (m.includes("offers_banner_image_url_valid")) return "Upload the banner image again.";
  if (m.includes("could not find the function") || m.includes("schema cache")) return "This needs the latest offers database update.";
  if (m.includes("row-level security") || m.includes("permission denied")) return "Only a super admin can manage offers.";
  return message;
}

// The shop can have more rows than one API page returns.
async function fetchAll<T>(table: "products" | "product_variants", columns: string): Promise<T[]> {
  const rows: T[] = [];
  for (let from = 0; ; from += PAGE) {
    const { data, error } = await supabase.from(table).select(columns).order("id").range(from, from + PAGE - 1);
    if (error) throw error;
    rows.push(...((data ?? []) as unknown as T[]));
    if (!data || data.length < PAGE) return rows;
  }
}

export default function Offers() {
  const queryClient = useQueryClient();
  const [tab, setTab] = useState<OfferKind>("cart_unlock");
  const [editing, setEditing] = useState<OfferForm | null>(null);
  const [deleting, setDeleting] = useState<OfferRow | null>(null);
  const [confirmMaster, setConfirmMaster] = useState<boolean | null>(null);

  const { data: offers = [], isLoading } = useQuery({
    queryKey: OFFERS_KEY,
    queryFn: async () => {
      const { data, error } = await supabase.from("offers").select("*").order("starts_at", { ascending: false });
      if (error) throw error;
      return (data ?? []) as OfferRow[];
    },
  });

  const { data: items = [] } = useQuery({
    queryKey: [...OFFERS_KEY, "items"],
    queryFn: async () => {
      const { data, error } = await supabase.from("offer_items").select("*").order("display_order");
      if (error) throw error;
      return (data ?? []) as OfferItemRow[];
    },
  });

  const { data: catalog } = useQuery({
    queryKey: [...OFFERS_KEY, "catalog"],
    queryFn: async () => {
      const [products, variants] = await Promise.all([
        fetchAll<CatalogProduct>("products", "id, name, price, member_price, is_active"),
        fetchAll<CatalogVariant>("product_variants", "id, product_id, label, price, member_price, is_active"),
      ]);
      return { products: products.sort((a, b) => a.name.localeCompare(b.name)), variants };
    },
    staleTime: 5 * 60 * 1000,
  });

  const { data: masterOn = false } = useQuery({
    queryKey: ["platform-settings", "offers_settings"],
    queryFn: async () => {
      const { data } = await supabase.from("platform_settings").select("value").eq("key", "offers_settings").maybeSingle();
      return (data?.value as { enabled?: boolean } | null)?.enabled === true;
    },
  });

  // Usage per offer (Stage C). Absent until that migration is applied.
  const { data: statsById } = useQuery({
    queryKey: [...OFFERS_KEY, "stats"],
    queryFn: async () => {
      const { data, error } = await (supabase as any).rpc("admin_offer_stats");
      if (error) return new Map<string, OfferStats>();
      return new Map(((data ?? []) as unknown as OfferStats[]).map((r) => [r.offer_id, r]));
    },
    refetchInterval: 60 * 1000,
  });

  const setMaster = useMutation({
    mutationFn: async (enabled: boolean) => {
      const { error } = await (supabase as any).rpc("admin_set_offers_enabled", { p_enabled: enabled });
      if (error) throw error;
    },
    onSuccess: (_d, enabled) => {
      toast.success(enabled ? "Customers can now see and use live offers" : "Offers are hidden from customers");
      setConfirmMaster(null);
      queryClient.invalidateQueries({ queryKey: ["platform-settings", "offers_settings"] });
      queryClient.invalidateQueries({ queryKey: ["offers-settings"] });
      queryClient.invalidateQueries({ queryKey: ["active-offers"] });
    },
    onError: (e: Error) => { setConfirmMaster(null); toast.error(friendlyError(e.message)); },
  });

  const productsById = useMemo(() => new Map((catalog?.products ?? []).map((p) => [p.id, p])), [catalog]);
  const variantsById = useMemo(() => new Map((catalog?.variants ?? []).map((v) => [v.id, v])), [catalog]);
  const variantsByProduct = useMemo(() => {
    const m = new Map<string, CatalogVariant[]>();
    for (const v of catalog?.variants ?? []) m.set(v.product_id, [...(m.get(v.product_id) ?? []), v]);
    return m;
  }, [catalog]);
  const itemsByOffer = useMemo(() => {
    const m = new Map<string, OfferItemRow[]>();
    for (const it of items) m.set(it.offer_id, [...(m.get(it.offer_id) ?? []), it]);
    return m;
  }, [items]);

  const refresh = () => queryClient.invalidateQueries({ queryKey: OFFERS_KEY });

  const save = useMutation({
    mutationFn: async (form: OfferForm) => {
      const { p_offer, p_items } = toSavePayload(form);
      const { error } = await supabase.rpc("admin_save_offer", { p_offer, p_items });
      if (error) throw error;
    },
    onSuccess: (_d, form) => {
      toast.success(form.id ? "Offer updated" : "Offer created");
      setEditing(null);
      refresh();
    },
    onError: (e: Error) => toast.error(friendlyError(e.message)),
  });

  const toggle = useMutation({
    mutationFn: async ({ id, active }: { id: string; active: boolean }) => {
      const { error } = await supabase.rpc("admin_set_offer_active", { p_offer_id: id, p_active: active });
      if (error) throw error;
    },
    onSuccess: (_d, v) => { toast.success(v.active ? "Offer switched on" : "Offer switched off"); refresh(); },
    onError: (e: Error) => toast.error(friendlyError(e.message)),
  });

  const remove = useMutation({
    mutationFn: async (id: string) => {
      const { error } = await supabase.from("offers").delete().eq("id", id);
      if (error) throw error;
    },
    onSuccess: () => { toast.success("Offer deleted"); setDeleting(null); refresh(); },
    onError: (e: Error) => toast.error(friendlyError(e.message)),
  });

  const openEdit = (o: OfferRow) => {
    const formItems = (itemsByOffer.get(o.id) ?? []).flatMap((it) => {
      const p = productsById.get(it.product_id);
      if (!p) return [];
      const v = it.variant_id ? variantsById.get(it.variant_id) : undefined;
      return [{
        product_id: it.product_id,
        variant_id: it.variant_id,
        name: p.name,
        variant_label: v?.label ?? null,
        price: Number(v ? v.price : p.price),
        member_price: v ? v.member_price : p.member_price,
        offer_price: String(it.offer_price),
        product_active: p.is_active && (v ? v.is_active : true),
      }];
    });
    setEditing({
      id: o.id,
      kind: o.kind,
      name: o.name,
      description: o.description ?? "",
      starts_at: isoToIstInput(o.starts_at),
      ends_at: o.ends_at ? isoToIstInput(o.ends_at) : "",
      is_active: o.is_active,
      min_cart_value: o.min_cart_value != null ? String(o.min_cart_value) : "",
      max_units_per_order: String(o.max_units_per_order),
      max_units_per_customer: o.max_units_per_customer != null ? String(o.max_units_per_customer) : "",
      customer_limit_period: o.customer_limit_period,
      total_units_cap: o.total_units_cap != null ? String(o.total_units_cap) : "",
      audience: o.audience,
      banner_image_url: o.banner_image_url ?? "",
      items: formItems,
    });
  };

  const now = new Date();

  return (
    <AdminLayout>
      <div className="space-y-6">
        <div>
          <h1 className="flex items-center gap-2 text-2xl font-bold tracking-tight sm:text-3xl">
            <Gift className="h-6 w-6" /> Offers & Promotions
          </h1>
          <p className="text-sm text-muted-foreground sm:text-base">Set up ₹9 offers, festival prices and daily deals.</p>
        </div>

        <Card className={masterOn ? "border-green-300 dark:border-green-800" : ""}>
          <CardContent className="flex flex-col gap-3 p-4 sm:flex-row sm:items-center sm:justify-between">
            <div className="flex items-start gap-3">
              <Power className={`mt-0.5 h-5 w-5 shrink-0 ${masterOn ? "text-green-600" : "text-muted-foreground"}`} />
              <div>
                <p className="font-semibold">Offers for customers: {masterOn ? "On" : "Off"}</p>
                <p className="text-sm text-muted-foreground">
                  {masterOn
                    ? "Live offers show on the website and app, and checkout charges the offer prices."
                    : "Customers don't see any offer and pay normal prices. Prepare and schedule offers now; switch this on when you're ready."}
                </p>
              </div>
            </div>
            <div className="flex items-center gap-2 self-end sm:self-auto">
              <span className="text-xs text-muted-foreground">{masterOn ? "On" : "Off"}</span>
              <Switch
                aria-label={masterOn ? "Switch offers off for customers" : "Switch offers on for customers"}
                checked={masterOn}
                disabled={setMaster.isPending}
                onCheckedChange={(c) => setConfirmMaster(c)}
              />
            </div>
          </CardContent>
        </Card>

        <Tabs value={tab} onValueChange={(v) => setTab(v as OfferKind)}>
          <TabsList className="grid h-auto w-full grid-cols-3 sm:inline-flex sm:w-auto">
            {OFFER_KINDS.map((k) => (
              <TabsTrigger key={k} value={k} className="text-xs sm:text-sm">{KIND_CONFIG[k].tab}</TabsTrigger>
            ))}
          </TabsList>

          {OFFER_KINDS.map((k) => {
            const list = offers.filter((o) => o.kind === k);
            return (
              <TabsContent key={k} value={k} className="space-y-4">
                <div className="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
                  <div className="space-y-1">
                    <p className="text-sm text-muted-foreground">{KIND_CONFIG[k].help}</p>
                    {k === "cart_unlock" && (
                      <p className="flex items-start gap-1.5 text-xs text-muted-foreground">
                        <Info className="mt-0.5 h-3.5 w-3.5 shrink-0" />
                        Across all ₹9 offers together, a customer gets at most 1 ₹9 item per order and 1 per day. Coupons never
                        discount ₹9 items, and ₹9 items don't count toward the minimum cart amount.
                      </p>
                    )}
                  </div>
                  <Button className="w-full shrink-0 sm:w-auto" onClick={() => setEditing(emptyOfferForm(k))} disabled={!catalog}>
                    <Plus className="mr-2 h-4 w-4" /> {KIND_CONFIG[k].newLabel}
                  </Button>
                </div>

                {isLoading ? (
                  <div className="flex justify-center py-8"><div className="h-8 w-8 animate-spin rounded-full border-b-2 border-primary" /></div>
                ) : list.length === 0 ? (
                  <Card><CardContent className="py-10 text-center text-sm text-muted-foreground">No offers here yet.</CardContent></Card>
                ) : (
                  <div className="grid gap-3 lg:grid-cols-2">
                    {list.map((o) => {
                      const status = offerStatus(o, now);
                      const its = itemsByOffer.get(o.id) ?? [];
                      const names = its.slice(0, 3).map((it) => {
                        const p = productsById.get(it.product_id);
                        const v = it.variant_id ? variantsById.get(it.variant_id) : undefined;
                        return `${p?.name ?? "Product"}${v ? ` (${v.label})` : ""} ₹${it.offer_price}`;
                      });
                      return (
                        <Card key={o.id}>
                          <CardContent className="space-y-3 p-4">
                            <div className="flex items-start justify-between gap-3">
                              <div className="min-w-0">
                                <p className="break-words font-semibold">{o.name}</p>
                                <Badge variant="secondary" className={`mt-1 ${statusTone[status]}`}>{STATUS_LABELS[status]}</Badge>
                              </div>
                              <div className="flex items-center gap-2">
                                <span className="text-xs text-muted-foreground">{o.is_active ? "On" : "Off"}</span>
                                <Switch
                                  aria-label={`Switch ${o.name} ${o.is_active ? "off" : "on"}`}
                                  checked={o.is_active}
                                  disabled={toggle.isPending}
                                  onCheckedChange={(c) => toggle.mutate({ id: o.id, active: c })}
                                />
                              </div>
                            </div>
                            <p className="flex items-start gap-1.5 text-sm text-muted-foreground">
                              <CalendarClock className="mt-0.5 h-4 w-4 shrink-0" />
                              <span>{formatIst(o.starts_at)} → {o.ends_at ? formatIst(o.ends_at) : "no end date"}</span>
                            </p>
                            <div className="space-y-1 text-sm">
                              {o.min_cart_value != null && <p>Cart of ₹{Number(o.min_cart_value).toLocaleString("en-IN")} or more</p>}
                              <p>{limitsSummary(o)}{o.audience !== "all" ? ` · ${AUDIENCE_LABELS[o.audience]}` : ""}</p>
                              <p className="text-muted-foreground">
                                {its.length === 0 ? "No products yet" : `${its.length} product${its.length > 1 ? "s" : ""}: ${names.join(", ")}${its.length > 3 ? ", …" : ""}`}
                              </p>
                            </div>
                            {(() => {
                              const st = statsById?.get(o.id);
                              if (!st) return null;
                              const left = o.total_units_cap != null ? Math.max(o.total_units_cap - st.units - st.held_units, 0) : null;
                              return (
                                <div className="rounded-md bg-muted/50 p-2.5 text-xs">
                                  <p className="mb-1 flex items-center gap-1 font-semibold"><BarChart3 className="h-3.5 w-3.5" /> Usage (paid orders, not cancelled)</p>
                                  <div className="grid grid-cols-2 gap-x-3 gap-y-0.5 sm:grid-cols-3">
                                    <span>Sold: <strong>{st.units}</strong></span>
                                    <span>Today: <strong>{st.units_today}</strong></span>
                                    <span>Orders: <strong>{st.orders}</strong></span>
                                    <span>Customers: <strong>{st.customers}</strong></span>
                                    <span>Sales: <strong>{inr(st.revenue)}</strong></span>
                                    <span>Discount given: <strong>{inr(st.savings)}</strong></span>
                                    {st.held_units > 0 && <span>In checkout now: <strong>{st.held_units}</strong></span>}
                                    {left != null && <span>Left: <strong>{left}</strong> of {o.total_units_cap}</span>}
                                  </div>
                                </div>
                              );
                            })()}
                            <div className="flex gap-2">
                              <Button size="sm" variant="outline" onClick={() => openEdit(o)} disabled={!catalog}>
                                <Pencil className="mr-1 h-3 w-3" /> Edit
                              </Button>
                              <Button size="sm" variant="ghost" className="text-destructive" onClick={() => setDeleting(o)}>
                                <Trash2 className="mr-1 h-3 w-3" /> Delete
                              </Button>
                            </div>
                          </CardContent>
                        </Card>
                      );
                    })}
                  </div>
                )}
              </TabsContent>
            );
          })}
        </Tabs>
      </div>

      {editing && catalog && (
        <OfferDialog
          key={editing.id ?? `new-${editing.kind}`}
          initial={editing}
          products={catalog.products}
          variantsByProduct={variantsByProduct}
          saving={save.isPending}
          onCancel={() => setEditing(null)}
          onSave={(f) => save.mutate(f)}
        />
      )}

      <AlertDialog open={confirmMaster !== null} onOpenChange={(o) => { if (!o && !setMaster.isPending) setConfirmMaster(null); }}>
        <AlertDialogContent>
          <AlertDialogHeader>
            <AlertDialogTitle>{confirmMaster ? "Switch offers on for customers?" : "Switch offers off for customers?"}</AlertDialogTitle>
            <AlertDialogDescription>
              {confirmMaster
                ? "Every offer that is switched on and inside its dates will show on the website and app straight away, and checkout will charge the offer prices."
                : "Customers stop seeing offers and pay normal prices from now on. Payments already in progress keep the price they were shown."}
            </AlertDialogDescription>
          </AlertDialogHeader>
          <AlertDialogFooter>
            <AlertDialogCancel disabled={setMaster.isPending}>Cancel</AlertDialogCancel>
            <AlertDialogAction disabled={setMaster.isPending} onClick={(e) => { e.preventDefault(); if (confirmMaster !== null) setMaster.mutate(confirmMaster); }}>
              {confirmMaster ? "Switch on" : "Switch off"}
            </AlertDialogAction>
          </AlertDialogFooter>
        </AlertDialogContent>
      </AlertDialog>

      <AlertDialog open={!!deleting} onOpenChange={(o) => { if (!o) setDeleting(null); }}>
        <AlertDialogContent>
          <AlertDialogHeader>
            <AlertDialogTitle>Delete “{deleting?.name}”?</AlertDialogTitle>
            <AlertDialogDescription>
              The offer and its product list are removed. To pause an offer instead, switch it off.
            </AlertDialogDescription>
          </AlertDialogHeader>
          <AlertDialogFooter>
            <AlertDialogCancel>Cancel</AlertDialogCancel>
            <AlertDialogAction onClick={() => deleting && remove.mutate(deleting.id)}>Delete</AlertDialogAction>
          </AlertDialogFooter>
        </AlertDialogContent>
      </AlertDialog>
    </AdminLayout>
  );
}
