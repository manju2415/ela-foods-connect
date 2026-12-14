import { useEffect, useRef, useState } from "react";
import { useNavigate } from "react-router-dom";
import { useAuth } from "@/contexts/AuthContext";
import { useCart } from "@/contexts/CartContext";
import { useUserRole } from "@/hooks/useUserRole";
import { useMemberPricing } from "@/hooks/useMemberPricing";
import { supabase } from "@/integrations/supabase/client";
import type { Tables } from "@/integrations/supabase/types";
import Header from "@/components/Header";
import Footer from "@/components/Footer";
import { DeliveryScheduler } from "@/components/checkout/DeliveryScheduler";
import { DeliveryLocationPicker } from "@/components/checkout/DeliveryLocationPicker";
import { ExpressDeliveryOption } from "@/components/checkout/ExpressDeliveryOption";
import type { ExpressQuote } from "@/lib/expressDelivery";
import { Button } from "@/components/ui/button";
import { Card, CardContent, CardHeader, CardTitle } from "@/components/ui/card";
import { Input } from "@/components/ui/input";
import { Label } from "@/components/ui/label";
import { RadioGroup, RadioGroupItem } from "@/components/ui/radio-group";
import { Separator } from "@/components/ui/separator";
import { Skeleton } from "@/components/ui/skeleton";
import { useToast } from "@/hooks/use-toast";
import { MapPin, Plus, Wallet, CreditCard, Ticket, X, Check, Store } from "lucide-react";
import { initiateRazorpayPayment, isPaymentCancelled, preloadRazorpayScript } from "@/utils/razorpay";
import { realEmailOrEmpty, validateEmail } from "@/lib/email";
import { PostOrderProducts } from "@/components/PostOrderProducts";

import { useShippingSettings } from "@/hooks/useShippingSettings";
import { Capacitor } from "@capacitor/core";
import { hapticSuccess } from "@/lib/haptics";
import { useStorePickupStockMap } from "@/hooks/useStorePickupStock";
import { useOffersSettings } from "@/hooks/useOffers";
import { lineTotal, offerUnitsByLine, regularSubtotal, type OfferLine } from "@/lib/offers";
import { useQuery } from "@tanstack/react-query";
import {
  AlertDialog,
  AlertDialogAction,
  AlertDialogCancel,
  AlertDialogContent,
  AlertDialogDescription,
  AlertDialogFooter,
  AlertDialogHeader,
  AlertDialogTitle,
} from "@/components/ui/alert-dialog";
import {
  Dialog,
  DialogContent,
  DialogHeader,
  DialogTitle,
  DialogTrigger,
} from "@/components/ui/dialog";
import { format } from "date-fns";

interface Address {
  id: string;
  full_name: string;
  phone: string;
  address_line1: string;
  address_line2: string | null;
  city: string;
  state: string;
  postal_code: string;
  country: string;
  label: string;
  is_default: boolean;
  // Optional map pin; travels to the order inside shipping_address.
  latitude?: number | null;
  longitude?: number | null;
  location_confirmed_at?: string | null;
}

/** preview_checkout: the server's own pricing of this checkout (a dry run). */
interface CheckoutPreview {
  success: boolean;
  error?: string;
  subtotal?: number;
  discount_amount?: number;
  shipping_amount?: number;
  total_amount?: number;
  wallet_used?: number;
  offer_lines?: OfferLine[];
  offer_savings?: number;
}

interface WalletData {
  balance: number;
  withdrawable_balance: number;
  purchase_only_balance: number;
}

interface Coupon {
  id: string;
  code: string;
  discount_type: string;
  discount_value: number;
  min_order_amount: number;
  max_discount_amount: number | null;
  usage_count: number;
  usage_limit: number | null;
  valid_until: string | null;
}

const Checkout = () => {
  const { user } = useAuth();
  const { items, totalPrice, memberTotalPrice, clearCart, refreshCart, removeFromCart, updateQuantity } = useCart();
  const { isMember } = useUserRole();
  const memberPricing = useMemberPricing();
  const navigate = useNavigate();
  const { toast } = useToast();

  // Member price for members (and for everyone while registration is off), MRP otherwise
  const effectiveTotalPrice = memberPricing ? memberTotalPrice : totalPrice;
  const { calculateShipping } = useShippingSettings();

  const [addresses, setAddresses] = useState<Address[]>([]);
  const [wallet, setWallet] = useState<WalletData>({ balance: 0, withdrawable_balance: 0, purchase_only_balance: 0 });
  const [selectedAddressId, setSelectedAddressId] = useState<string>("");
  const [useWallet, setUseWallet] = useState(true);
  const [paymentMethod] = useState<"online">("online");
  const [loading, setLoading] = useState(true);
  const [placing, setPlacing] = useState(false);
  const [showAddAddress, setShowAddAddress] = useState(false);
  const [couponCode, setCouponCode] = useState("");
  const [appliedCoupon, setAppliedCoupon] = useState<Coupon | null>(null);
  const [couponLoading, setCouponLoading] = useState(false);
  const [couponError, setCouponError] = useState("");
  const [selectedDeliveryDate, setSelectedDeliveryDate] = useState<Date | null>(null);
  const [selectedDeliverySlotId, setSelectedDeliverySlotId] = useState<string | null>(null);
  const [hasDeliveryDate, setHasDeliveryDate] = useState(true);
  const [fulfillmentType, setFulfillmentType] = useState<"delivery" | "store_pickup">("delivery");
  const [pickupStoreId, setPickupStoreId] = useState<string | null>(null);
  const [pickupStores, setPickupStores] = useState<Tables<"stores">[]>([]);
  const [contactEmail, setContactEmail] = useState("");
  const [emailError, setEmailError] = useState<string | null>(null);
  const [orderPlaced, setOrderPlaced] = useState<{ orderNumber: string; amount: number } | null>(null);
  // Express Delivery: only counts while the server says this address qualifies.
  const [expressSelected, setExpressSelected] = useState(false);
  const [expressQuote, setExpressQuote] = useState<ExpressQuote | null>(null);
  const [expressRecheck, setExpressRecheck] = useState(0);
  const isExpress = fulfillmentType === "delivery" && expressSelected && !!expressQuote?.eligible;
  const isNativeApp = Capacitor.isNativePlatform();

  // Installed app: success haptic once the order is confirmed (observes the
  // existing state only — the payment flow itself is untouched).
  useEffect(() => {
    if (orderPlaced) hapticSuccess();
  }, [orderPlaced]);

  // Store-pickup stock (store_inventory) is tracked separately from each
  // product's central stock_quantity, and the product listing/cart now
  // treats a product as available if either pool has stock — but Home
  // Delivery can only ever draw from the central pool. Cart items that are
  // only coverable by a pickup store's stock must not be allowed through on
  // Home Delivery, or the order would be rejected at the final step.
  const { data: storePickupStockMap } = useStorePickupStockMap(items.map((item) => item.product_id));
  const pickupOnlyItems = items.filter((item) => {
    const centralStock = item.variant?.stock_quantity ?? item.product.stock_quantity ?? 0;
    if (item.quantity <= centralStock) return false;
    const pickupStock = storePickupStockMap?.get(item.product_id) ?? 0;
    return item.quantity <= pickupStock;
  });

  // Stock as place_order_atomic will see it for the chosen fulfilment: home
  // delivery draws only on central stock; pickup uses the store's own row if
  // it has one, else central stock (20260908000000_pickup_stock_fallback_to_central).
  const { data: pickupStoreStock } = useQuery({
    queryKey: ["checkout-store-stock", pickupStoreId, items.map((item) => item.product_id).sort().join(",")],
    queryFn: async () => {
      const { data } = await supabase
        .from("store_inventory")
        .select("product_id, stock_quantity")
        .eq("store_id", pickupStoreId!)
        .in("product_id", items.map((item) => item.product_id));
      return new Map((data || []).map((row) => [row.product_id, row.stock_quantity ?? 0]));
    },
    enabled: fulfillmentType === "store_pickup" && !!pickupStoreId && items.length > 0,
  });
  const stockIssues = items.flatMap((item) => {
    const centralStock = item.variant?.stock_quantity ?? item.product.stock_quantity ?? 0;
    let available = centralStock;
    if (fulfillmentType === "store_pickup") {
      if (!pickupStoreId) return [];
      available = pickupStoreStock?.get(item.product_id) ?? centralStock;
    }
    if (item.quantity <= available) return [];
    return [{ item, available: Math.max(available, 0), pickupOnly: fulfillmentType === "delivery" && pickupOnlyItems.includes(item) }];
  });
  const itemLabel = (item: (typeof items)[number]) =>
    `${item.product.name}${item.variant?.label ? ` (${item.variant.label})` : ""}`;
  const [showStockDialog, setShowStockDialog] = useState(false);
  const [fixingStock, setFixingStock] = useState(false);
  const [continueAfterStockFix, setContinueAfterStockFix] = useState(false);

  // The stock loaded with the cart may be stale by the time the customer
  // reaches checkout — re-read it once here.
  useEffect(() => {
    refreshCart();
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, []);

  // Removes / trims the unavailable items; the effect further down then
  // carries on with placing the order once the cart has reloaded.
  const removeUnavailableAndContinue = async () => {
    setFixingStock(true);
    for (const { item, available } of stockIssues) {
      if (available <= 0) await removeFromCart(item.id);
      else await updateQuantity(item.id, available);
    }
    setFixingStock(false);
    setShowStockDialog(false);
    setContinueAfterStockFix(true);
  };


  const [newAddress, setNewAddress] = useState({
    full_name: "",
    phone: "",
    address_line1: "",
    address_line2: "",
    city: "",
    state: "",
    postal_code: "",
    label: "Home",
  });

  // Start fetching Razorpay's script now so it is ready when Pay is tapped.
  useEffect(() => {
    preloadRazorpayScript();
  }, []);

  useEffect(() => {
    if (!user) {
      navigate("/auth?redirect=/checkout");
      return;
    }
    if (items.length === 0 && !orderPlaced) {
      navigate("/products");
      return;
    }
    if (!orderPlaced) fetchData();
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [user, items.length, navigate, orderPlaced]);

  // Placing an order swaps in the confirmation view in-page (no route change),
  // so the router-level scroll reset doesn't cover it — reset manually.
  useEffect(() => {
    if (orderPlaced) window.scrollTo(0, 0);
  }, [orderPlaced]);

  const fetchData = async () => {
    if (!user) return;

    setLoading(true);
    const [addressRes, walletRes, storesRes, profileRes] = await Promise.all([
      supabase.from("addresses").select("*").eq("user_id", user.id).order("is_default", { ascending: false }),
      supabase.from("wallets").select("balance, withdrawable_balance, purchase_only_balance").eq("user_id", user.id).maybeSingle(),
      supabase.from("stores").select("*").eq("is_active", true).order("display_order"),
      supabase.from("profiles").select("email").eq("id", user.id).maybeSingle(),
    ]);

    setContactEmail(realEmailOrEmpty(profileRes.data?.email) || realEmailOrEmpty(user.email));

    if (storesRes.data) setPickupStores(storesRes.data);


    if (addressRes.data) {
      setAddresses(addressRes.data);
      const defaultAddr = addressRes.data.find((a) => a.is_default);
      if (defaultAddr) {
        setSelectedAddressId(defaultAddr.id);
      } else if (addressRes.data.length > 0) {
        setSelectedAddressId(addressRes.data[0].id);
      }
    }

    if (walletRes.data) {
      setWallet({
        balance: walletRes.data.balance || 0,
        withdrawable_balance: walletRes.data.withdrawable_balance || 0,
        purchase_only_balance: walletRes.data.purchase_only_balance || 0,
      });
    }

    setLoading(false);
  };

  const handleAddAddress = async () => {
    if (!user) return;

    if (!newAddress.full_name || !newAddress.phone || !newAddress.address_line1 || 
        !newAddress.city || !newAddress.state || !newAddress.postal_code) {
      toast({
        title: "Missing Fields",
        description: "Please fill in all required fields.",
        variant: "destructive",
      });
      return;
    }
    if (!/^[6-9]\d{9}$/.test(newAddress.phone.replace(/\D/g, "")) || !/^\d{6}$/.test(newAddress.postal_code)) {
      toast({ title: "Invalid address", description: "Enter a valid 10-digit mobile number and 6-digit postal code.", variant: "destructive" });
      return;
    }

    const { data, error } = await supabase
      .from("addresses")
      .insert({
        user_id: user.id,
        full_name: newAddress.full_name,
        phone: newAddress.phone,
        address_line1: newAddress.address_line1,
        address_line2: newAddress.address_line2 || null,
        city: newAddress.city,
        state: newAddress.state,
        postal_code: newAddress.postal_code,
        label: newAddress.label,
        is_default: addresses.length === 0,
      })
      .select()
      .single();

    if (error) {
      toast({
        title: "Error",
        description: "Failed to add address.",
        variant: "destructive",
      });
    } else {
      toast({
        title: "Address Added",
        description: "Your address has been saved.",
      });
      setAddresses([...addresses, data]);
      setSelectedAddressId(data.id);
      setShowAddAddress(false);
      setNewAddress({
        full_name: "",
        phone: "",
        address_line1: "",
        address_line2: "",
        city: "",
        state: "",
        postal_code: "",
        label: "Home",
      });
    }
  };

  const applyCoupon = async () => {
    if (!couponCode.trim()) return;
    setCouponLoading(true);
    setCouponError("");

    const { data, error } = await supabase
      .from("coupons")
      .select("*")
      .eq("code", couponCode.toUpperCase())
      .eq("is_active", true)
      .maybeSingle();

    if (error || !data) {
      setCouponError("Invalid or expired coupon code");
      setCouponLoading(false);
      return;
    }

    if (data.min_order_amount && couponBase < data.min_order_amount) {
      setCouponError(`Minimum order amount is ₹${data.min_order_amount}`);
      setCouponLoading(false);
      return;
    }

    if (data.audience === "members" && !isMember) {
      setCouponError("This coupon is only for members");
      setCouponLoading(false);
      return;
    }

    if (data.audience === "non_members" && isMember) {
      setCouponError("This coupon is only for non-member customers");
      setCouponLoading(false);
      return;
    }

    if (data.first_order_only && user) {
      const { count } = await supabase
        .from("orders")
        .select("id", { count: "exact", head: true })
        .eq("user_id", user.id)
        .neq("status", "cancelled");
      if ((count || 0) > 0) {
        setCouponError("This coupon is valid on your first order only");
        setCouponLoading(false);
        return;
      }
    }

    if (data.usage_limit && data.usage_count >= data.usage_limit) {
      setCouponError("Coupon usage limit reached");
      setCouponLoading(false);
      return;
    }


    if (data.valid_until && new Date(data.valid_until) < new Date()) {
      setCouponError("Coupon has expired");
      setCouponLoading(false);
      return;
    }

    setAppliedCoupon(data);
    setCouponLoading(false);
    toast({
      title: "Coupon Applied!",
      description: `Discount of ${data.discount_type === "percentage" ? data.discount_value + "%" : "₹" + data.discount_value} applied`,
    });
  };

  const removeCoupon = () => {
    setAppliedCoupon(null);
    setCouponCode("");
    setCouponError("");
  };

  const calculateDiscount = () => {
    if (!appliedCoupon) return 0;
    let discount = 0;
    if (appliedCoupon.discount_type === "percentage") {
      discount = (effectiveTotalPrice * appliedCoupon.discount_value) / 100;
    } else {
      discount = appliedCoupon.discount_value;
    }
    if (appliedCoupon.max_discount_amount) {
      discount = Math.min(discount, appliedCoupon.max_discount_amount);
    }
    return Math.min(discount, effectiveTotalPrice);
  };

  // Offers: while switched on, the totals shown come from the server's own
  // pricing of this exact checkout (preview_checkout, a dry run that saves
  // nothing), and the payment is only started for that same total. With
  // offers off, nothing below is used and the page works exactly as before.
  const { enabled: offersOn } = useOffersSettings();
  const previewItems = items.map((item) => ({ product_id: item.product_id, variant_id: item.variant_id || null, quantity: item.quantity }));
  const previewAddressBase = fulfillmentType === "delivery" ? addresses.find((address) => address.id === selectedAddressId) : null;
  // Before an address is chosen, price as a plain home delivery (the fee doesn't depend on the address).
  const previewAddress = fulfillmentType === "store_pickup"
    ? { apply_offers: true }
    : previewAddressBase
      ? { ...previewAddressBase, ...(isExpress ? { delivery_type: "express" } : {}), apply_offers: true }
      : { address_line1: "-", apply_offers: true };
  const offerPreviewQuery = useQuery({
    queryKey: ["checkout-offer-preview", user?.id ?? null, JSON.stringify([previewItems, previewAddress, fulfillmentType, pickupStoreId, appliedCoupon?.code ?? null, useWallet])],
    queryFn: async (): Promise<CheckoutPreview> => {
      const { data, error } = await (supabase as any).rpc("preview_checkout", {
        p_items: previewItems,
        p_shipping_address: previewAddress,
        p_fulfillment_type: fulfillmentType,
        p_pickup_store_id: fulfillmentType === "store_pickup" ? pickupStoreId ?? undefined : undefined,
        p_coupon_code: appliedCoupon?.code || undefined,
        p_use_wallet: useWallet,
      });
      if (error) throw error;
      return (data ?? { success: false }) as unknown as CheckoutPreview;
    },
    enabled: offersOn && !!user && items.length > 0 && !orderPlaced,
    staleTime: 10 * 1000,
    placeholderData: (prev) => prev,
    retry: 1,
  });
  const offerPreview = offersOn ? offerPreviewQuery.data : undefined;
  const serverTotals = offerPreview?.success && typeof offerPreview.total_amount === "number" ? offerPreview : null;
  const offerPreviewError = offersOn && offerPreview && !offerPreview.success ? offerPreview.error : null;
  const checkingPrices = offersOn && offerPreviewQuery.isFetching;
  // Coupon minimums count regular-priced items only (offer items never count).
  const couponBase = serverTotals ? regularSubtotal(Number(serverTotals.subtotal), serverTotals.offer_lines) : effectiveTotalPrice;
  const offerLinesByLine = offerUnitsByLine(serverTotals?.offer_lines);

  const handlePlaceOrder = async () => {
    if (stockIssues.length > 0) {
      setShowStockDialog(true);
      return;
    }
    if (fulfillmentType === "delivery" && !selectedAddressId) {
      toast({ title: "Select Address", description: "Please select a delivery address.", variant: "destructive" });
      return;
    }
    if (fulfillmentType === "store_pickup" && !pickupStoreId) {
      toast({ title: "Select Store", description: "Please select a store for pickup.", variant: "destructive" });
      return;
    }
    if (!hasDeliveryDate && !isExpress) {
      toast({ title: "No delivery date", description: "No delivery date is available for all the items in your cart.", variant: "destructive" });
      return;
    }
    if (!user) return;

    let validEmail = "";
    if (finalAmount > 0) {
      const validated = validateEmail(contactEmail);
      if (!validated.value) {
        setEmailError(validated.error || "Please enter a valid email address");
        toast({ title: "Email Required", description: validated.error || "Please enter a valid email address for your receipt.", variant: "destructive" });
        return;
      }
      validEmail = validated.value;
      setEmailError(null);
      await supabase.from("profiles").update({ email: validEmail }).eq("id", user.id);
    }

    const selectedAddress = fulfillmentType === "delivery" ? addresses.find((address) => address.id === selectedAddressId) : null;
    const selectedStore = fulfillmentType === "store_pickup" ? pickupStores.find((store) => store.id === pickupStoreId) : null;
    const baseShippingAddress = selectedStore ? {
      full_name: "Store Pickup", phone: selectedStore.phone || "", address_line1: selectedStore.address_line1,
      address_line2: selectedStore.address_line2, city: selectedStore.city, state: selectedStore.state,
      postal_code: selectedStore.postal_code, country: "India", email: validEmail,
    } : selectedAddress ? { ...selectedAddress, email: validEmail, ...(isExpress ? { delivery_type: "express" } : {}) } : {};
    // Offers: ask the server to apply live offers (it ignores this while they're off).
    const shippingAddress = offersOn ? { ...baseShippingAddress, apply_offers: true } : baseShippingAddress;

    setPlacing(true);
    const cartItems = items.map((item) => ({ product_id: item.product_id, variant_id: item.variant_id || null, quantity: item.quantity }));
    // Express is delivered today (the server's IST date) and has no slot.
    const deliveryDate = isExpress
      ? expressQuote?.delivery_date ?? null
      : selectedDeliveryDate ? format(selectedDeliveryDate, "yyyy-MM-dd") : null;
    const deliverySlotId = isExpress ? null : selectedDeliverySlotId;

    const finishOrder = async (title: string, orderId: string, orderNumber: string, amount: number) => {
      try { await supabase.functions.invoke("send-order-confirmation", { body: { order_id: orderId } }); } catch (emailError) { console.error("Confirmation email error:", emailError); }
      await clearCart();
      toast({ title, description: `Order ${orderNumber} placed successfully.` });
      setOrderPlaced({ orderNumber, amount });
      setPlacing(false);
    };

    // Payment first: nothing is written to orders, wallet or stock until the
    // server has verified the Razorpay payment — the server then creates the
    // order itself (also via webhook / hourly sweep if this screen is closed).
    if (finalAmount > 0) {
      try {
        await initiateRazorpayPayment({
          amount: finalAmount,
          purpose: "member_order",
          notes: { description: "Ela Bazar order" },
          attemptContext: {
            purpose: "member_order",
            user_id: user.id,
            customer_name: selectedAddress?.full_name || user.user_metadata?.full_name || "",
            customer_phone: selectedAddress?.phone || user.phone || "",
            customer_email: validEmail,
            items: cartItems,
            coupon_code: appliedCoupon?.code || null,
            checkout: {
              items: cartItems,
              shipping_address: shippingAddress,
              fulfillment_type: fulfillmentType,
              pickup_store_id: fulfillmentType === "store_pickup" ? pickupStoreId : null,
              coupon_code: appliedCoupon?.code || null,
              use_wallet: useWallet,
              preferred_delivery_date: deliveryDate,
              preferred_delivery_slot_id: deliverySlotId,
              // Offers: the total on screen came from the server; refuse to start
              // a payment for any other amount (razorpay-create-order checks it).
              ...(serverTotals ? { expected_total: finalAmount } : {}),
            },
          },
          prefill: { name: selectedAddress?.full_name || user.user_metadata?.full_name || "", contact: selectedAddress?.phone || user.phone || "", email: validEmail },
          onSuccess: async (response) => {
            // The server created the order while verifying; look it up by payment id.
            let order: { id: string; order_number: string; total_amount: number } | null = null;
            for (let i = 0; i < 10 && !order; i++) {
              const { data: found } = await supabase.from("orders").select("id, order_number, total_amount")
                .eq("user_id", user.id).eq("idempotency_key", `rzp:${response.razorpay_payment_id}`).maybeSingle();
              if (found) order = found;
              else await new Promise((r) => setTimeout(r, 1500));
            }
            if (order) {
              await finishOrder("Payment Successful!", order.id, order.order_number, Number(order.total_amount));
            } else {
              await clearCart();
              toast({ title: "Payment received", description: "Your order is being confirmed. It will appear in My Orders shortly." });
              setPlacing(false);
              navigate("/dashboard");
            }
          },
          onFailure: async (paymentError) => {
            console.error("Payment failed:", paymentError);
            if (isPaymentCancelled(paymentError)) {
              toast({ title: "Payment cancelled", description: "No order was placed and nothing was charged. You can try again." });
            } else {
              toast({ title: "Payment not completed", description: paymentError?.message || "No order was placed. Please try again.", variant: "destructive" });
            }
            await fetchData();
            setPlacing(false);
          },
        });
      } catch (paymentError) {
        const priceChanged = (paymentError as { code?: string } | null)?.code === "PRICE_CHANGED";
        toast({
          title: priceChanged ? "Your total has changed" : "Could not start payment",
          description: paymentError instanceof Error ? paymentError.message : "No order was placed. Please try again.",
          variant: "destructive",
        });
        if (offersOn) void offerPreviewQuery.refetch();
        if (isExpress) setExpressRecheck((n) => n + 1);
        await fetchData();
        setPlacing(false);
      }
      return;
    }

    // Fully covered by wallet — no online payment, so the order is placed directly.
    const { data, error } = await supabase.rpc("place_order_atomic", {
      p_user_id: user.id,
      p_items: cartItems,
      p_shipping_address: shippingAddress,
      p_fulfillment_type: fulfillmentType,
      p_pickup_store_id: fulfillmentType === "store_pickup" ? pickupStoreId : null,
      p_coupon_code: appliedCoupon?.code || null,
      p_use_wallet: useWallet,
      p_payment_method: paymentMethod,
      p_preferred_delivery_date: deliveryDate,
      p_preferred_delivery_slot_id: deliverySlotId,
      p_idempotency_key: crypto.randomUUID(),
    });
    const result = data as { success: boolean; error?: string; code?: string; order_id?: string; order_number?: string; total_amount?: number } | null;
    if (error || !result?.success) {
      toast({
        title: result?.code === "OUT_OF_STOCK" ? "Stock changed" : result?.code === "EXPRESS_UNAVAILABLE" ? "Express Delivery unavailable" : "Order failed",
        description: result?.error || error?.message || "Please try again.",
        variant: "destructive",
      });
      if (result?.code === "OUT_OF_STOCK") await refreshCart();
      if (result?.code === "EXPRESS_UNAVAILABLE") {
        setExpressSelected(false);
        setExpressRecheck((n) => n + 1);
      }
      await fetchData();
      setPlacing(false);
      return;
    }
    if (Number(result.total_amount) > 0) {
      // Wallet balance changed since the page loaded; undo and ask to pay online.
      await supabase.from("orders").update({ status: "cancelled", payment_status: "failed" }).eq("id", result.order_id!);
      toast({ title: "Wallet balance changed", description: "Please review the amount and pay online.", variant: "destructive" });
      await fetchData();
      setPlacing(false);
      return;
    }
    await finishOrder("Order Placed!", result.order_id!, result.order_number!, 0);
  };

  // "Yes, remove & place order": continue once the trimmed cart is in state.
  useEffect(() => {
    if (!continueAfterStockFix || fixingStock) return;
    setContinueAfterStockFix(false);
    if (items.length > 0 && stockIssues.length === 0) handlePlaceOrder();
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [continueAfterStockFix, fixingStock, items]);

  if (!user) {
    return null;
  }

  if (orderPlaced) {
    return (
      <div className="min-h-screen bg-background">
        <Header />
        <main className="container mx-auto px-4 py-8 space-y-10">
          <div className="max-w-lg mx-auto text-center space-y-6">
            <div className="mx-auto w-20 h-20 rounded-full bg-green-100 dark:bg-green-900/30 flex items-center justify-center">
              <Check className="h-10 w-10 text-green-600" />
            </div>
            <div>
              <h2 className="text-2xl font-bold text-foreground">Order Placed!</h2>
              <p className="text-muted-foreground mt-2">Thank you for shopping with us.</p>
            </div>
            <Card>
              <CardContent className="pt-6 space-y-3">
                <div className="flex justify-between"><span className="text-muted-foreground">Order ID</span><span className="font-mono font-semibold">{orderPlaced.orderNumber}</span></div>
                <div className="flex justify-between"><span className="text-muted-foreground">Amount</span><span className="font-semibold text-primary">₹{orderPlaced.amount.toFixed(2)}</span></div>
              </CardContent>
            </Card>
            <div className="flex gap-3 justify-center flex-wrap">
              <Button onClick={() => navigate("/dashboard?tab=orders")}>View My Orders</Button>
              <Button variant="outline" onClick={() => navigate("/products")}>Continue Shopping</Button>
            </div>
          </div>
          <div className="max-w-5xl mx-auto px-1">
            <PostOrderProducts />
          </div>
        </main>
        <Footer />
      </div>
    );
  }

  if (items.length === 0) {
    return null;
  }

  // Offers on: the server's figures (serverTotals). Otherwise the same
  // browser-side figures as before.
  const subtotalDisplay = serverTotals ? Number(serverTotals.subtotal) : effectiveTotalPrice;
  const discountAmount = serverTotals ? Number(serverTotals.discount_amount ?? 0) : calculateDiscount();
  const shippingAmountDisplay = serverTotals ? Number(serverTotals.shipping_amount ?? 0) : calculateShipping(effectiveTotalPrice, fulfillmentType, isExpress);
  const offerSavings = serverTotals ? Number(serverTotals.offer_savings ?? 0) : 0;
  const purchaseOnlyBalance = wallet.purchase_only_balance;
  const withdrawableBalance = wallet.withdrawable_balance;
  const totalWalletBalance = wallet.balance;
  
  // Calculate wallet usage for display: purchase-only first, then withdrawable
  const amountAfterDiscount = subtotalDisplay - discountAmount + shippingAmountDisplay;
  const purchaseOnlyUsed = useWallet ? Math.min(purchaseOnlyBalance, amountAfterDiscount) : 0;
  const remainingAfterPurchaseOnly = amountAfterDiscount - purchaseOnlyUsed;
  const withdrawableUsed = useWallet ? Math.min(withdrawableBalance, remainingAfterPurchaseOnly) : 0;
  const totalWalletUsed = purchaseOnlyUsed + withdrawableUsed;
  const finalAmount = serverTotals ? Number(serverTotals.total_amount) : amountAfterDiscount - totalWalletUsed;

  // Shared by the in-page button and the installed app's sticky pay bar.
  // Stock problems don't disable the button: tapping it explains which item
  // is short and offers to remove it (see the stock dialog below).
  const payBlockedReason = !hasDeliveryDate && !isExpress
    ? "No delivery date is available for the items in your cart."
    : fulfillmentType === "delivery"
      ? !selectedAddressId ? "Add or select a delivery address to place your order." : null
      : !pickupStoreId ? "Select a pickup store to place your order." : null;
  const payDisabled = placing || fixingStock || !!payBlockedReason || checkingPrices;
  const stockNotice = stockIssues.length > 0
    ? `${stockIssues.map(({ item }) => item.product.name).join(", ")} ${stockIssues.length > 1 ? "are" : "is"} not available in the quantity you selected. Tap Place Order to remove ${stockIssues.length > 1 ? "them" : "it"} and continue.`
    : null;
  const payHint = stockNotice || (placing ? null : payBlockedReason);
  const payLabel = placing ? "Processing..." : checkingPrices ? "Checking prices..." : finalAmount > 0 ? `Pay ₹${finalAmount.toFixed(2)} & Place Order` : "Place Order";

  return (
    <div className="min-h-screen bg-background">
      <Header />

      <main className={`container mx-auto px-4 ${isNativeApp ? "py-4" : "py-8"}`}>
        {/* The app shows "Checkout" in its title bar. */}
        <h1 className={isNativeApp ? "hidden" : "text-3xl font-bold text-foreground mb-8"}>Checkout</h1>

        <div className="grid lg:grid-cols-3 gap-8">
          {/* Left Column - Address & Payment */}
          <div className="lg:col-span-2 space-y-6">
            {/* Fulfillment Type Toggle */}
            {pickupStores.length > 0 && (
              <Card>
                <CardHeader>
                  <CardTitle className="flex items-center gap-2">
                    <Store className="h-5 w-5" />
                    Fulfillment Type
                  </CardTitle>
                </CardHeader>
                <CardContent>
                  <RadioGroup
                    value={fulfillmentType}
                    onValueChange={(v) => {
                      setFulfillmentType(v as "delivery" | "store_pickup");
                      if (v === "delivery") setPickupStoreId(null);
                    }}
                    className="grid grid-cols-2 gap-4"
                  >
                    <div className={`flex items-center gap-3 p-4 rounded-lg border cursor-pointer transition-colors ${fulfillmentType === "delivery" ? "border-primary bg-primary/5" : "border-border"}`}>
                      <RadioGroupItem value="delivery" id="delivery" />
                      <label htmlFor="delivery" className="cursor-pointer">
                        <p className="font-medium">Home Delivery</p>
                        <p className="text-sm text-muted-foreground">Delivered to your address</p>
                      </label>
                    </div>
                    <div className={`flex items-center gap-3 p-4 rounded-lg border cursor-pointer transition-colors ${fulfillmentType === "store_pickup" ? "border-primary bg-primary/5" : "border-border"}`}>
                      <RadioGroupItem value="store_pickup" id="store_pickup" />
                      <label htmlFor="store_pickup" className="cursor-pointer">
                        <p className="font-medium">Store Pickup</p>
                        <p className="text-sm text-muted-foreground">Pick up from a store</p>
                      </label>
                    </div>
                  </RadioGroup>

                  {fulfillmentType === "store_pickup" && (
                    <div className="mt-4 space-y-3">
                      <Label className="text-sm font-medium">Select Store</Label>
                      <RadioGroup value={pickupStoreId || ""} onValueChange={setPickupStoreId}>
                        {pickupStores.map((s) => (
                          <div
                            key={s.id}
                            className={`flex items-start gap-3 p-4 rounded-lg border transition-colors ${pickupStoreId === s.id ? "border-primary bg-primary/5" : "border-border"}`}
                          >
                            <RadioGroupItem value={s.id} id={s.id} className="mt-1" />
                            <label htmlFor={s.id} className="flex-1 cursor-pointer">
                              <p className="font-semibold">{s.name}</p>
                              <p className="text-sm text-muted-foreground">{s.address_line1}, {s.city}, {s.state}</p>
                              {s.opening_time && s.closing_time && (
                                <p className="text-xs text-muted-foreground mt-1">Hours: {s.opening_time.slice(0, 5)} - {s.closing_time.slice(0, 5)}</p>
                              )}
                            </label>
                          </div>
                        ))}
                      </RadioGroup>
                    </div>
                  )}

                  {fulfillmentType === "delivery" && pickupOnlyItems.length > 0 && (
                    <p className="mt-4 text-sm text-destructive">
                      {pickupOnlyItems.map((item) => item.product.name).join(", ")}{" "}
                      {pickupOnlyItems.length > 1 ? "are" : "is"} only available for store pickup right now —
                      switch to Store Pickup above to order {pickupOnlyItems.length > 1 ? "them" : "it"}.
                    </p>
                  )}
                </CardContent>
              </Card>
            )}

            {/* Delivery Address - only shown for home delivery */}
            {fulfillmentType === "delivery" && (
            <Card>
              <CardHeader>
                <CardTitle className="flex items-center gap-2">
                  <MapPin className="h-5 w-5" />
                  Delivery Address
                </CardTitle>
              </CardHeader>
              <CardContent>
                {loading ? (
                  <div className="space-y-3">
                    <Skeleton className="h-20 w-full" />
                    <Skeleton className="h-20 w-full" />
                  </div>
                ) : addresses.length === 0 ? (
                  <div className="text-center py-6">
                    <MapPin className="h-12 w-12 mx-auto text-muted-foreground mb-4" />
                    <p className="text-muted-foreground mb-4">No addresses saved</p>
                    <Dialog open={showAddAddress} onOpenChange={setShowAddAddress}>
                      <DialogTrigger asChild>
                        <Button>
                          <Plus className="h-4 w-4 mr-2" />
                          Add Address
                        </Button>
                      </DialogTrigger>
                      <DialogContent className="max-w-md">
                        <DialogHeader>
                          <DialogTitle>Add New Address</DialogTitle>
                        </DialogHeader>
                        <AddressForm
                          address={newAddress}
                          onChange={setNewAddress}
                          onSave={handleAddAddress}
                        />
                      </DialogContent>
                    </Dialog>
                  </div>
                ) : (
                  <div className="space-y-4">
                    <RadioGroup value={selectedAddressId} onValueChange={setSelectedAddressId}>
                      {addresses.map((address) => (
                        <div
                          key={address.id}
                          className={`flex items-start gap-3 p-4 rounded-lg border transition-colors ${
                            selectedAddressId === address.id
                              ? "border-primary bg-primary/5"
                              : "border-border"
                          }`}
                        >
                          <RadioGroupItem value={address.id} id={address.id} className="mt-1" />
                          <label htmlFor={address.id} className="flex-1 cursor-pointer">
                            <div className="flex items-center gap-2 mb-1">
                              <span className="font-semibold">{address.full_name}</span>
                              <span className="text-xs bg-muted px-2 py-0.5 rounded">
                                {address.label}
                              </span>
                            </div>
                            <p className="text-sm text-muted-foreground">
                              {address.address_line1}
                              {address.address_line2 && `, ${address.address_line2}`}
                            </p>
                            <p className="text-sm text-muted-foreground">
                              {address.city}, {address.state} {address.postal_code}
                            </p>
                            <p className="text-sm text-muted-foreground">Phone: {address.phone}</p>
                          </label>
                        </div>
                      ))}
                    </RadioGroup>

                    <DeliveryLocationPicker
                      address={addresses.find((address) => address.id === selectedAddressId)}
                      onConfirmed={(addressId, location) =>
                        setAddresses((current) => current.map((address) => (address.id === addressId ? { ...address, ...location } : address)))
                      }
                    />

                    <Dialog open={showAddAddress} onOpenChange={setShowAddAddress}>
                      <DialogTrigger asChild>
                        <Button variant="outline" className="w-full">
                          <Plus className="h-4 w-4 mr-2" />
                          Add New Address
                        </Button>
                      </DialogTrigger>
                      <DialogContent className="max-w-md">
                        <DialogHeader>
                          <DialogTitle>Add New Address</DialogTitle>
                        </DialogHeader>
                        <AddressForm
                          address={newAddress}
                          onChange={setNewAddress}
                          onSave={handleAddAddress}
                        />
                      </DialogContent>
                    </Dialog>
                  </div>
                )}
              </CardContent>
            </Card>
            )}

            {/* Express Delivery - hidden unless enabled by an admin */}
            {fulfillmentType === "delivery" && selectedAddressId && (
              <ExpressDeliveryOption
                latitude={addresses.find((address) => address.id === selectedAddressId)?.latitude}
                longitude={addresses.find((address) => address.id === selectedAddressId)?.longitude}
                productIds={items.map((item) => item.product_id)}
                selected={expressSelected}
                onSelectedChange={setExpressSelected}
                onQuoteChange={setExpressQuote}
                recheckKey={expressRecheck}
              />
            )}

            {/* Delivery Scheduling */}
            {!isExpress && (
              <DeliveryScheduler
                selectedDate={selectedDeliveryDate}
                selectedSlotId={selectedDeliverySlotId}
                onDateChange={setSelectedDeliveryDate}
                onSlotChange={setSelectedDeliverySlotId}
                productIds={items.map((item) => item.product_id)}
                onAvailabilityChange={setHasDeliveryDate}
              />
            )}

            {/* Payment Options */}
            <Card>
              <CardHeader>
                <CardTitle className="flex items-center gap-2">
                  <CreditCard className="h-5 w-5" />
                  Payment Method
                </CardTitle>
              </CardHeader>
              <CardContent className="space-y-4">
                {totalWalletBalance > 0 && (
                  <div
                    className={`p-4 rounded-lg border cursor-pointer transition-colors ${
                      useWallet ? "border-primary bg-primary/5" : "border-border"
                    }`}
                    onClick={() => setUseWallet(!useWallet)}
                  >
                    <div className="flex items-center justify-between mb-2">
                      <div className="flex items-center gap-3">
                        <Wallet className="h-5 w-5 text-primary" />
                        <p className="font-medium">Use Wallet Balance</p>
                      </div>
                      <input
                        type="checkbox"
                        checked={useWallet}
                        onChange={() => {}}
                        className="h-5 w-5 accent-primary"
                      />
                    </div>
                    <div className="ml-8 space-y-1 text-sm">
                      <div className="flex justify-between text-muted-foreground">
                        <span>Purchase Credits:</span>
                        <span className="text-foreground">₹{purchaseOnlyBalance.toFixed(2)}</span>
                      </div>
                      <div className="flex justify-between text-muted-foreground">
                        <span>Withdrawable Balance:</span>
                        <span className="text-foreground">₹{withdrawableBalance.toFixed(2)}</span>
                      </div>
                      {useWallet && totalWalletUsed > 0 && (
                        <div className="flex justify-between font-medium text-primary pt-1 border-t">
                          <span>Will use:</span>
                          <span>-₹{totalWalletUsed.toFixed(2)}</span>
                        </div>
                      )}
                    </div>
                  </div>
                )}

                {/* Online Payment */}
                <div className="p-4 rounded-lg border border-primary bg-primary/5">
                  <div className="flex items-center gap-3">
                    <CreditCard className="h-5 w-5 text-primary" />
                    <div>
                      <p className="font-medium">Pay Online (Razorpay)</p>
                      <p className="text-sm text-muted-foreground">
                        UPI, Credit/Debit Card, Net Banking, Wallets
                      </p>
                    </div>
                    <Check className="h-5 w-5 text-primary ml-auto" />
                  </div>
                </div>

                {finalAmount > 0 && (
                  <div className="space-y-2">
                    <Label htmlFor="paymentEmail">Email Address</Label>
                    <Input
                      id="paymentEmail"
                      type="email"
                      inputMode="email"
                      placeholder="you@example.com"
                      value={contactEmail}
                      onChange={(e) => {
                        setContactEmail(e.target.value);
                        if (emailError) setEmailError(null);
                      }}
                      maxLength={255}
                      className={emailError ? "border-destructive" : ""}
                    />
                    {emailError ? (
                      <p className="text-sm text-destructive">{emailError}</p>
                    ) : (
                      <p className="text-xs text-muted-foreground">
                        Your payment receipt will be sent to this email.
                      </p>
                    )}
                  </div>
                )}

              </CardContent>
            </Card>

            {/* Coupon Code */}
            <Card>
              <CardHeader>
                <CardTitle className="flex items-center gap-2">
                  <Ticket className="h-5 w-5" />
                  Promo Code
                </CardTitle>
              </CardHeader>
              <CardContent>
                {appliedCoupon ? (
                  <div className="flex items-center justify-between p-3 rounded-lg bg-green-50 border border-green-200">
                    <div className="flex items-center gap-2">
                      <Check className="h-4 w-4 text-green-600" />
                      <span className="font-mono font-semibold">{appliedCoupon.code}</span>
                      <span className="text-sm text-green-600">
                        -{appliedCoupon.discount_type === "percentage" 
                          ? `${appliedCoupon.discount_value}%` 
                          : `₹${appliedCoupon.discount_value}`}
                      </span>
                    </div>
                    <Button variant="ghost" size="sm" onClick={removeCoupon}>
                      <X className="h-4 w-4" />
                    </Button>
                  </div>
                ) : (
                  <div className="space-y-2">
                    <div className="flex gap-2">
                      <Input
                        placeholder="Enter promo code"
                        value={couponCode}
                        onChange={(e) => setCouponCode(e.target.value.toUpperCase())}
                        className="font-mono"
                      />
                      <Button onClick={applyCoupon} disabled={couponLoading || !couponCode.trim()}>
                        {couponLoading ? "..." : "Apply"}
                      </Button>
                    </div>
                    {couponError && (
                      <p className="text-sm text-destructive">{couponError}</p>
                    )}
                  </div>
                )}
              </CardContent>
            </Card>
          </div>

          {/* Right Column - Order Summary */}
          <div>
            <Card className="sticky top-24">
              <CardHeader>
                <CardTitle>Order Summary</CardTitle>
              </CardHeader>
              <CardContent className="space-y-4">
                {/* Items */}
                <div className="space-y-3 max-h-60 overflow-y-auto">
                  {items.map((item, idx) => (
                    <div key={item.id} className="flex gap-3">
                      <img
                        src={item.product.images?.[0] || "/placeholder.svg"}
                        alt={item.product.name}
                        className="w-16 h-16 object-cover rounded"
                      />
                      <div className="flex-1 min-w-0">
                        <p className="font-medium text-sm line-clamp-2">
                          {item.product.name}{item.variant?.label ? ` — ${item.variant.label}` : ""}
                        </p>
                        <p className="text-sm text-muted-foreground">Qty: {item.quantity}</p>
                        {(() => {
                          const issue = stockIssues.find((i) => i.item.id === item.id);
                          if (!issue) return null;
                          return (
                            <p className="text-xs font-medium text-destructive">
                              {issue.available <= 0 ? "Out of stock" : `Only ${issue.available} available`}
                              {issue.pickupOnly ? " for home delivery" : ""}
                            </p>
                          );
                        })()}
                        {(() => {
                          const unit = memberPricing
                            ? (item.variant ? (item.variant.member_price ?? item.variant.price) : (item.product.member_price || item.product.price))
                            : (item.variant?.price ?? item.product.price);
                          const offerLines = offerLinesByLine.get(idx + 1);
                          if (!offerLines?.length) {
                            return <p className="text-sm font-semibold">₹{(unit * item.quantity).toFixed(2)}</p>;
                          }
                          return (
                            <>
                              <p className="text-sm font-semibold">
                                ₹{lineTotal(item.quantity, Number(unit), offerLines).toFixed(2)}{" "}
                                <span className="text-xs font-normal text-muted-foreground line-through">₹{(unit * item.quantity).toFixed(2)}</span>
                              </p>
                              <p className="text-xs font-medium text-rose-700 dark:text-rose-300">
                                {offerLines.map((l) => `${l.units} × ₹${Number(l.unit_price)} offer price`).join(" + ")}
                              </p>
                            </>
                          );
                        })()}
                      </div>
                    </div>
                  ))}
                </div>

                <Separator />

                {/* Pricing */}
                <div className="space-y-2">
                {(() => {
                  // Same figures as the pay button (server-priced while offers are on).
                  const shippingAmount = shippingAmountDisplay;

                  return (
                    <>
                      <div className="flex justify-between text-sm">
                        <span className="text-muted-foreground">Subtotal</span>
                        <span>₹{subtotalDisplay.toFixed(2)}</span>
                      </div>
                      {offerSavings > 0 && (
                        <div className="flex justify-between text-sm text-rose-700 dark:text-rose-300">
                          <span>Offer savings (included)</span>
                          <span>₹{offerSavings.toFixed(2)}</span>
                        </div>
                      )}
                      <div className="flex justify-between text-sm">
                        <span className="text-muted-foreground">Delivery</span>
                        {shippingAmount === 0 ? (
                          <span className="text-green-600">Free</span>
                        ) : (
                          <span>₹{shippingAmount.toFixed(2)}</span>
                        )}
                      </div>
                      {discountAmount > 0 && (
                        <div className="flex justify-between text-sm text-green-600">
                          <span>Coupon Discount</span>
                          <span>-₹{discountAmount.toFixed(2)}</span>
                        </div>
                      )}
                      {totalWalletUsed > 0 && (
                        <>
                          {purchaseOnlyUsed > 0 && (
                            <div className="flex justify-between text-sm text-green-600">
                              <span>Purchase Credits Used</span>
                              <span>-₹{purchaseOnlyUsed.toFixed(2)}</span>
                            </div>
                          )}
                          {withdrawableUsed > 0 && (
                            <div className="flex justify-between text-sm text-green-600">
                              <span>Wallet Balance Used</span>
                              <span>-₹{withdrawableUsed.toFixed(2)}</span>
                            </div>
                          )}
                        </>
                      )}
                      <Separator />
                      <div className="flex justify-between font-semibold text-lg">
                        <span>Total</span>
                        <span className="text-primary">₹{finalAmount.toFixed(2)}</span>
                      </div>
                    </>
                  );
                })()}
                </div>

                {offerPreviewError && (
                  <p className="text-xs text-muted-foreground text-center">
                    Couldn't confirm offer prices: {offerPreviewError}. The final amount is checked before payment.
                  </p>
                )}
                {!isNativeApp && payHint && (
                  <p className="text-sm text-destructive text-center">{payHint}</p>
                )}
                <Button
                  className={isNativeApp ? "hidden" : "w-full"}
                  size="lg"
                  onClick={handlePlaceOrder}
                  disabled={payDisabled}
                >
                  {payLabel}
                </Button>

                {finalAmount > 0 && (
                  <p className="text-xs text-muted-foreground text-center">
                    Payment is required to place your order.
                  </p>
                )}
                <p className="text-xs text-muted-foreground text-center">
                  By placing this order, you agree to our Terms & Conditions
                </p>
              </CardContent>
            </Card>
          </div>
        </div>
      </main>

      {/* Installed app: the final pay action stays at the bottom of the screen. */}
      {isNativeApp && (
        <>
          <div aria-hidden className="h-24" />
          <div className="fixed bottom-0 left-0 right-0 z-40 border-t bg-background px-4 pt-3 safe-area-pb shadow-[0_-4px_12px_rgba(0,0,0,0.06)]">
            {payHint && <p className="pb-2 text-xs font-medium text-destructive">{payHint}</p>}
            <div className="flex items-center gap-3 pb-3">
              <div className="min-w-0">
                <p className="text-xs text-muted-foreground">{finalAmount > 0 ? "To pay" : "Total"}</p>
                <p className="text-lg font-extrabold leading-tight">₹{finalAmount.toFixed(2)}</p>
              </div>
              <Button className="h-12 flex-1 rounded-xl text-base" onClick={handlePlaceOrder} disabled={payDisabled}>
                {placing ? "Processing..." : finalAmount > 0 ? `Pay ₹${finalAmount.toFixed(2)}` : "Place Order"}
              </Button>
            </div>
          </div>
        </>
      )}

      <AlertDialog open={showStockDialog} onOpenChange={(open) => !fixingStock && setShowStockDialog(open)}>
        <AlertDialogContent>
          <AlertDialogHeader>
            <AlertDialogTitle>
              {stockIssues.length > 1 ? "Some items are not available" : "Item not available"}
            </AlertDialogTitle>
            <AlertDialogDescription asChild>
              <div className="space-y-2 text-sm text-muted-foreground">
                {stockIssues.map(({ item, available, pickupOnly }) => (
                  <p key={item.id}>
                    {available <= 0 ? (
                      <><span className="font-semibold text-foreground">{itemLabel(item)}</span> is not available{pickupOnly ? " for home delivery" : ""} at the moment.</>
                    ) : (
                      <>Only <span className="font-semibold text-foreground">{available}</span> of <span className="font-semibold text-foreground">{itemLabel(item)}</span> {available > 1 ? "are" : "is"} available{pickupOnly ? " for home delivery" : ""} (you added {item.quantity}).</>
                    )}
                  </p>
                ))}
                <p className="pt-1">
                  {stockIssues.every((i) => i.available <= 0)
                    ? `Do you want to remove ${stockIssues.length > 1 ? "them" : "it"} and proceed with your order?`
                    : "Do you want to update your cart to the available quantity and proceed with your order?"}
                </p>
              </div>
            </AlertDialogDescription>
          </AlertDialogHeader>
          <AlertDialogFooter>
            <AlertDialogCancel disabled={fixingStock}>No, go back</AlertDialogCancel>
            <AlertDialogAction
              disabled={fixingStock}
              onClick={(e) => {
                e.preventDefault();
                removeUnavailableAndContinue();
              }}
            >
              {fixingStock ? "Updating..." : "Yes, remove & place order"}
            </AlertDialogAction>
          </AlertDialogFooter>
        </AlertDialogContent>
      </AlertDialog>

      <Footer />
    </div>
  );
};

interface AddressFormProps {
  address: {
    full_name: string;
    phone: string;
    address_line1: string;
    address_line2: string;
    city: string;
    state: string;
    postal_code: string;
    label: string;
  };
  onChange: (address: AddressFormProps["address"]) => void;
  onSave: () => void;
}

const AddressForm = ({ address, onChange, onSave }: AddressFormProps) => {
  return (
    <div className="space-y-4">
      <div className="grid grid-cols-2 gap-4">
        <div className="space-y-2">
          <Label htmlFor="full_name">Full Name *</Label>
          <Input
            id="full_name"
            value={address.full_name}
            onChange={(e) => onChange({ ...address, full_name: e.target.value })}
          />
        </div>
        <div className="space-y-2">
          <Label htmlFor="phone">Phone *</Label>
          <Input
            id="phone"
            value={address.phone}
            onChange={(e) => onChange({ ...address, phone: e.target.value })}
          />
        </div>
      </div>

      <div className="space-y-2">
        <Label htmlFor="address_line1">Address Line 1 *</Label>
        <Input
          id="address_line1"
          value={address.address_line1}
          onChange={(e) => onChange({ ...address, address_line1: e.target.value })}
        />
      </div>

      <div className="space-y-2">
        <Label htmlFor="address_line2">Address Line 2</Label>
        <Input
          id="address_line2"
          value={address.address_line2}
          onChange={(e) => onChange({ ...address, address_line2: e.target.value })}
        />
      </div>

      <div className="grid grid-cols-2 gap-4">
        <div className="space-y-2">
          <Label htmlFor="city">City *</Label>
          <Input
            id="city"
            value={address.city}
            onChange={(e) => onChange({ ...address, city: e.target.value })}
          />
        </div>
        <div className="space-y-2">
          <Label htmlFor="state">State *</Label>
          <Input
            id="state"
            value={address.state}
            onChange={(e) => onChange({ ...address, state: e.target.value })}
          />
        </div>
      </div>

      <div className="grid grid-cols-2 gap-4">
        <div className="space-y-2">
          <Label htmlFor="postal_code">Postal Code *</Label>
          <Input
            id="postal_code"
            value={address.postal_code}
            onChange={(e) => onChange({ ...address, postal_code: e.target.value })}
          />
        </div>
        <div className="space-y-2">
          <Label htmlFor="label">Label</Label>
          <Input
            id="label"
            value={address.label}
            onChange={(e) => onChange({ ...address, label: e.target.value })}
            placeholder="Home, Office, etc."
          />
        </div>
      </div>

      <Button className="w-full" onClick={onSave}>
        Save Address
      </Button>
    </div>
  );
};

export default Checkout;
