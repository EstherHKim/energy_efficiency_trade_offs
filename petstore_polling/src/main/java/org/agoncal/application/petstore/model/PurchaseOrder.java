package org.agoncal.application.petstore.model;

import javax.persistence.*;
import javax.validation.Valid;
import javax.xml.bind.annotation.XmlRootElement;
import java.io.Serializable;
import java.util.Date;
import java.util.HashSet;
import java.util.Objects;
import java.util.Set;

@Entity
@Table(name = "purchase_order")
@XmlRootElement
@NamedQueries({
         @NamedQuery(name = PurchaseOrder.FIND_ALL, query = "SELECT o FROM PurchaseOrder o"),
         @NamedQuery(name = PurchaseOrder.FIND_BY_STATUS, query = "SELECT o FROM PurchaseOrder o WHERE o.status = :status ORDER BY o.id")
})
public class PurchaseOrder implements Serializable
{

   // ======================================
   // = Attributes =
   // ======================================

   @Id
   @GeneratedValue(strategy = GenerationType.AUTO)
   @Column(name = "id", updatable = false, nullable = false)
   private Long id;
   @Version
   @Column(name = "version")
   private int version;

   @Column(name = "order_date", updatable = false)
   @Temporal(TemporalType.DATE)
   private Date orderDate;

   @Column
   private Float totalWithoutVat;

   @Column(name = "vat_rate")
   private Float vatRate;

   @Column
   private Float vat;

   @Column
   private Float totalWithVat;

   @Column(name = "discount_rate")
   private Float discountRate;

   @Column
   private Float discount;

   @Column
   private Float total;

   @ManyToOne(fetch = FetchType.EAGER)
   @JoinColumn(name = "customer_fk", nullable = false)
   private Customer customer;

   @OneToMany(cascade = CascadeType.ALL, fetch = FetchType.EAGER)
   @JoinTable(name = "t_order_order_line", joinColumns = { @JoinColumn(name = "order_fk") }, inverseJoinColumns = {
            @JoinColumn(name = "order_line_fk") })
   private Set<OrderLine> orderLines = new HashSet<OrderLine>();

   @Embedded
   @Valid
   private Address deliveryAddress = new Address();

   @Embedded
   @Valid
   private CreditCard creditCard = new CreditCard();

   // Order fulfilment lifecycle status (added for the polling-vs-event experiment).
   // PENDING when placed, FULFILLED once the fulfilment step has processed it.
   @Column(name = "status")
   private String status;

   // End-to-end fulfilment latency instrumentation (placed -> fulfilled), epoch ms.
   // Added so the polling-vs-event experiment can hold a freshness SLO constant and
   // verify it. Identical in both versions to preserve GSMM fairness.
   @Column(name = "placed_at")
   private Long placedAt;

   @Column(name = "fulfilled_at")
   private Long fulfilledAt;

   // ======================================
   // = Constants =
   // ======================================

   public static final String FIND_ALL = "Order.findAll";
   public static final String FIND_BY_STATUS = "Order.findByStatus";
   public static final String STATUS_PENDING = "PENDING";
   public static final String STATUS_FULFILLED = "FULFILLED";

   // ======================================
   // = Constructors =
   // ======================================

   public PurchaseOrder()
   {
   }

   public PurchaseOrder(Customer customer, CreditCard creditCard, Address deliveryAddress)
   {
      this.customer = customer;
      this.creditCard = creditCard;
      this.deliveryAddress = deliveryAddress;
   }

   // ======================================
   // = Lifecycle Methods =
   // ======================================

   @PrePersist
   private void setDefaultData()
   {
      orderDate = new Date();
      if (status == null)
         status = STATUS_PENDING;
      if (placedAt == null)
         placedAt = System.currentTimeMillis();
   }

   // ======================================
   // = Getters & setters =
   // ======================================

   public Long getId()
   {
      return this.id;
   }

   public void setId(final Long id)
   {
      this.id = id;
   }

   public int getVersion()
   {
      return this.version;
   }

   public void setVersion(final int version)
   {
      this.version = version;
   }

   public Date getOrderDate()
   {
      return orderDate;
   }

   public void setOrderDate(Date orderDate)
   {
      this.orderDate = orderDate;
   }

   public Float getTotalWithoutVat()
   {
      return totalWithoutVat;
   }

   public void setTotalWithoutVat(Float totalWithoutVat)
   {
      this.totalWithoutVat = totalWithoutVat;
   }

   public Float getVatRate()
   {
      return vatRate;
   }

   public void setVatRate(Float vatRate)
   {
      this.vatRate = vatRate;
   }

   public Float getVat()
   {
      return vat;
   }

   public void setVat(Float vat)
   {
      this.vat = vat;
   }

   public Float getTotalWithVat()
   {
      return totalWithVat;
   }

   public void setTotalWithVat(Float totalWithVat)
   {
      this.totalWithVat = totalWithVat;
   }

   public Float getDiscountRate()
   {
      return discountRate;
   }

   public void setDiscountRate(Float discountRate)
   {
      this.discountRate = discountRate;
   }

   public Float getDiscount()
   {
      return discount;
   }

   public void setDiscount(Float discount)
   {
      this.discount = discount;
   }

   public Float getTotal()
   {
      return total;
   }

   public void setTotal(Float total)
   {
      this.total = total;
   }

   public Customer getCustomer()
   {
      return this.customer;
   }

   public void setCustomer(final Customer customer)
   {
      this.customer = customer;
   }

   public Set<OrderLine> getOrderLines()
   {
      return this.orderLines;
   }

   public void setOrderLines(final Set<OrderLine> orderLines)
   {
      this.orderLines = orderLines;
   }

   public Address getDeliveryAddress()
   {
      return deliveryAddress;
   }

   public void setDeliveryAddress(Address deliveryAddress)
   {
      this.deliveryAddress = deliveryAddress;
   }

   public CreditCard getCreditCard()
   {
      return creditCard;
   }

   public void setCreditCard(CreditCard creditCard)
   {
      this.creditCard = creditCard;
   }

   public String getStatus()
   {
      return status;
   }

   public void setStatus(String status)
   {
      this.status = status;
   }

   public Long getPlacedAt()
   {
      return placedAt;
   }

   public void setPlacedAt(Long placedAt)
   {
      this.placedAt = placedAt;
   }

   public Long getFulfilledAt()
   {
      return fulfilledAt;
   }

   public void setFulfilledAt(Long fulfilledAt)
   {
      this.fulfilledAt = fulfilledAt;
   }

   // ======================================
   // = Methods hash, equals, toString =
   // ======================================


    @Override
    public boolean equals(Object o) {
        if (this == o) return true;
        if (o == null || getClass() != o.getClass()) return false;
        PurchaseOrder that = (PurchaseOrder) o;
        return orderDate.equals(that.orderDate) && customer.equals(that.customer);
    }

    @Override
    public int hashCode() {
        return Objects.hash(orderDate, customer);
    }

    @Override
   public String toString()
   {
      return "PurchaseOrder{" +
               "id=" + id +
               ", version=" + version +
               ", orderDate=" + orderDate +
               ", totalWithoutVat=" + totalWithoutVat +
               ", vatRate=" + vatRate +
               ", vat=" + vat +
               ", totalWithVat=" + totalWithVat +
               ", discountRate=" + discountRate +
               ", discount=" + discount +
               ", total=" + total +
               ", customer=" + customer +
               ", orderLines=" + orderLines +
               ", deliveryAddress=" + deliveryAddress +
               ", creditCard=" + creditCard +
               '}';
   }
}
