import { I18n } from '../../common/i18n/I18n';
import { Metric, Palette } from '../../common/constants/ThemeConstants';
import { AppEvent, EventBus } from '../../common/utils/EventBus';
import { MemProbe } from '../../common/utils/MemProbe';
import { GlassCard } from '../../components/GlassCard';

const MODULE: string = 'FaqPage';

interface FaqItem {
  key: string;
  titleKey: string;
  bodyKey: string;
  icon: Resource;
}

const FAQ_ITEMS: FaqItem[] = [
  { key: 'limit28', titleKey: 'faq.q1', bodyKey: 'faq.a1', icon: $r('app.media.ic_clock') },
  { key: 'wedged', titleKey: 'faq.q2', bodyKey: 'faq.a2', icon: $r('app.media.ic_alert') },
  { key: 'flashGap', titleKey: 'faq.q3', bodyKey: 'faq.a3', icon: $r('app.media.ic_clock') },
  { key: 'nearLink', titleKey: 'faq.q4', bodyKey: 'faq.a4', icon: $r('app.media.ic_tab_device') },
  { key: 'linkFail', titleKey: 'faq.q5', bodyKey: 'faq.a5', icon: $r('app.media.ic_info') },
  { key: 'noEffect', titleKey: 'faq.q6', bodyKey: 'faq.a6', icon: $r('app.media.ic_tab_tone') },
  { key: 'hz16700', titleKey: 'faq.q7', bodyKey: 'faq.a7', icon: $r('app.media.ic_tab_tone') },
  { key: 'models', titleKey: 'faq.q8', bodyKey: 'faq.a8', icon: $r('app.media.ic_check') },
  { key: 'backup', titleKey: 'faq.q9', bodyKey: 'faq.a9', icon: $r('app.media.ic_upload') }
];

/** 常见问题（全屏浮层）：手风琴展开式排障说明 */
@Component
export struct FaqPage {
  @StorageProp('themeEpoch') themeEpoch: number = 0;
  topInset: number = 0;
  onClose: () => void = () => {
  };
  /** 默认展开首条（2.8 秒上限），提示用户卡片可点开收起 */
  @State expandedKey: string = FAQ_ITEMS[0].key;

  aboutToAppear(): void {
    MemProbe.mount(MODULE);
  }

  aboutToDisappear(): void {
    MemProbe.unmount(MODULE, true, this);
  }

  private toggle(key: string): void {
    this.getUIContext().animateTo({ duration: 220, curve: Curve.EaseOut }, () => {
      this.expandedKey = this.expandedKey === key ? '' : key;
    });
  }

  build() {
    Column() {
      this.buildTopBar()

      Scroll() {
        Column({ space: 12 }) {
          ForEach(FAQ_ITEMS, (item: FaqItem) => {
            this.buildFaqCard(item)
          }, (item: FaqItem) => item.key)

          GlassCard({ cardPadding: 14 }) {
            Row({ space: 12 }) {
              Image($r('app.media.ic_feedback'))
                .width(18)
                .height(18)
                .fillColor(Palette.ACCENT)
              Column({ space: 2 }) {
                Text(I18n.t('faq.moreTitle'))
                  .fontSize(14)
                  .fontWeight(FontWeight.Medium)
                  .fontColor(Palette.TEXT_PRIMARY)
                Text(I18n.t('faq.moreDesc'))
                  .fontSize(11)
                  .fontColor(Palette.TEXT_TERTIARY)
              }
              .layoutWeight(1)
              .alignItems(HorizontalAlign.Start)

              Image($r('app.media.ic_chevron_right'))
                .width(13)
                .height(13)
                .fillColor(Palette.TEXT_TERTIARY)
            }
            .width('100%')
            .onClick(() => {
              EventBus.emit(AppEvent.OPEN_FEEDBACK, 1);
            })
          }
        }
        .width('100%')
        .alignItems(HorizontalAlign.Start)
        .padding({
          left: Metric.PAGE_PADDING,
          right: Metric.PAGE_PADDING,
          top: 4,
          bottom: 28
        })
      }
      .layoutWeight(1)
      .width('100%')
      .scrollBar(BarState.Off)
      .edgeEffect(EdgeEffect.Spring)
    }
    .width('100%')
    .height('100%')
    .padding({ top: this.topInset })
    // 背景由 Index 外层的 AppBackdrop 统一绘制
  }

  @Builder
  buildFaqCard(item: FaqItem) {
    GlassCard({ cardPadding: 16 }) {
      Column() {
        Row({ space: 12 }) {
          Image(item.icon)
            .width(18)
            .height(18)
            .fillColor(this.expandedKey === item.key ? Palette.ACCENT : Palette.TEXT_SECONDARY)
          Text(I18n.t(item.titleKey))
            .fontSize(14)
            .fontWeight(FontWeight.Medium)
            .fontColor(Palette.TEXT_PRIMARY)
            .lineHeight(20)
            .layoutWeight(1)
          Image($r('app.media.ic_chevron_right'))
            .width(13)
            .height(13)
            .fillColor(this.expandedKey === item.key ? Palette.ACCENT : Palette.TEXT_TERTIARY)
            .rotate({ angle: this.expandedKey === item.key ? 90 : 0 })
        }
        .width('100%')
        .alignItems(VerticalAlign.Center)
        .onClick(() => {
          this.toggle(item.key);
        })

        if (this.expandedKey === item.key) {
          Divider()
            .color(Palette.FILL_FAINT)
            .margin({ top: 12, bottom: 12 })
          Text(I18n.t(item.bodyKey))
            .fontSize(13)
            .lineHeight(21)
            .fontColor(Palette.TEXT_SECONDARY)
            .width('100%')
        }
      }
      .width('100%')
    }
  }

  @Builder
  buildTopBar() {
    Row({ space: 12 }) {
      Stack() {
        Image($r('app.media.ic_chevron_right'))
          .width(16)
          .height(16)
          .fillColor(Palette.TEXT_PRIMARY)
          .rotate({ angle: 180 })
      }
      .width(36)
      .height(36)
      .borderRadius(18)
      .backgroundColor(Palette.GLASS_BTN)
      .onClick(() => {
        this.onClose();
      })

      Column({ space: 3 }) {
        Text(I18n.t('faq.title'))
          .fontSize(20)
          .fontWeight(FontWeight.Medium)
          .fontColor(Palette.TEXT_PRIMARY)
        Text(I18n.t('faq.subtitle'))
          .fontSize(10)
          .fontColor(Palette.TEXT_TERTIARY)
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)
    }
    .width('100%')
    .padding({
      left: Metric.PAGE_PADDING,
      right: Metric.PAGE_PADDING,
      top: 10,
      bottom: 14
    })
  }
}
