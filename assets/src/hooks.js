// hooks and callbacks
import AuthorizationHook from './hooks/Authorization'
import AdminHook from './hooks/Admin'
import AssistantComposerHook from './hooks/AssistantComposer'
import AssistantMessagesHook from './hooks/AssistantMessages'
import ProposalPreviewHook from './hooks/ProposalPreview'
import TranslationWorkHook from './hooks/TranslationWork'
import ModulePickerKeysHook from './hooks/ModulePickerKeys'
import WorkStatusHook from './hooks/WorkStatus'
import AssetFolderDropHook from './hooks/AssetFolderDrop'
import BlockFieldHook from './hooks/BlockField'
import BlockHook from './hooks/Block'
import BlockPlaceholderHook from './hooks/BlockPlaceholder'
import BlockWindowHook from './hooks/BlockWindow'
import CalendarHook from './hooks/Calendar'
import CodeEditorHook from './hooks/CodeEditor'
import CommandPaletteHook from './hooks/CommandPalette'
import ColorPickerHook from './hooks/ColorPicker'
import ConfirmClickHook from './hooks/ConfirmClick'
import DatePickerHook from './hooks/DatePicker'
import DetachedFormHook from './hooks/DetachedForm'
import DateTimePickerHook from './hooks/DateTimePicker'
import FieldBaseHook from './hooks/FieldBase'
import FloatingDropdownHook from './hooks/FloatingDropdown'
import FocalPointHook from './hooks/FocalPoint'
import ImageEditorHook from './hooks/ImageEditor'
import ImagePickerGridHook from './hooks/ImagePickerGrid'
import FormHook from './hooks/Form'
import { DraftPayload } from './hooks/Form/draftRecovery'
import GalleryTextEditorHook from './hooks/GalleryTextEditor'
import GalleryViewHook from './hooks/GalleryView'
import FrontendEditBridgeHook from './hooks/FrontendEditBridge'
import ListingHook from './hooks/Listing'
import ImpactVisualHook, { ImpactPages } from './hooks/ImpactVisual'
import LivePreviewHook from './hooks/LivePreview'
import MapURLParserHook from './hooks/MapURLParser'
import ModalHook from './hooks/Modal'
import ShortcutSheetHook from './hooks/ShortcutSheet'
import MultiSelectPickerHook from './hooks/MultiSelectPicker'
import PasskeyHook from './hooks/Passkey'
import WebhookSecretHook from './hooks/WebhookSecret'
import CopyTextHook from './hooks/CopyText'
import BlockSlotHook from './hooks/BlockSlot'
import MuxUploaderHook from './hooks/MuxUploader'
import BunnyUploaderHook from './hooks/BunnyUploader'
import CloudflareUploaderHook from './hooks/CloudflareUploader'
import VimeoUploaderHook from './hooks/VimeoUploader'
import NavigationHook from './hooks/Navigation'
import NoteComposerHook from './hooks/NoteComposer'
import PublishClosestInputHook from './hooks/PublishClosestInput'
import PublishInputHook from './hooks/PublishInput'
import PreviewChoicesHook from './hooks/PreviewChoices'
import RememberScrollPositionHook from './hooks/RememberScrollPosition'
import SelectFilterHook from './hooks/SelectFilter'
import SchedulerHook from './hooks/Scheduler'
import SlugHook from './hooks/Slug'
import SortableHook from './hooks/Sortable'
import SortableInputsForHook from './hooks/SortableInputsFor'
import SortableAssocsHook from './hooks/SortableAssocs'
import SortableBlocksHook from './hooks/SortableBlocks'
import SortableEmbedsHook from './hooks/SortableEmbeds'
import TableRowsHook from './hooks/TableRows'
import TenantSwitcherHook from './hooks/TenantSwitcher'
import StringListHook from './hooks/StringList'
import StructuredDataHook from './hooks/StructuredData'
import SubFormSortableHook from './hooks/SubFormSortable'
import SubmitHook from './hooks/Submit'
import SVGDropHook from './hooks/SVGDrop'
import TipTapHook from './hooks/TipTap'
import TransformerFieldsHook from './hooks/TransformerFields'
import TransformerSortableHook from './hooks/TransformerSortable'
import TransformerUploaderHook from './hooks/TransformerUploader'
import MediaDropHook from './hooks/MediaDrop'
import UploadManagerHook from './hooks/UploadManager'
import UploadTriggerHook from './hooks/UploadTrigger'
import VarLayoutHook from './hooks/VarLayout'
import VideoPickerGridHook from './hooks/VideoPickerGrid'
import VideoDimensionsHook from './hooks/VideoDimensions'
import VideoURLParserHook from './hooks/VideoURLParser'
import VideoPlayerHook from './hooks/VideoPlayer'
import { ReleaseChanges, ReleaseDialog, ReleasePreview } from './hooks/ReleaseChanges'

// Brando hooks
export default (app) => {
  return {
    'Brando.Authorization': AuthorizationHook(app),
    'Brando.Admin': AdminHook(app),
    'Brando.AssistantComposer': AssistantComposerHook(app),
    'Brando.AssistantMessages': AssistantMessagesHook(app),
    'Brando.ProposalPreview': ProposalPreviewHook(app),
    'Brando.ReleaseChanges': ReleaseChanges(app),
    'Brando.ReleaseDialog': ReleaseDialog(app),
    'Brando.ReleasePreview': ReleasePreview(app),
    'Brando.TranslationWork': TranslationWorkHook(app),
    'Brando.ModulePickerKeys': ModulePickerKeysHook(app),
    'Brando.WorkStatus': WorkStatusHook(app),
    'Brando.AssetFolderDrop': AssetFolderDropHook(app),
    'Brando.BlockField': BlockFieldHook(app),
    'Brando.Block': BlockHook(app),
    'Brando.BlockPlaceholder': BlockPlaceholderHook(app),
    'Brando.BlockWindow': BlockWindowHook(app),
    'Brando.Calendar': CalendarHook(app),
    'Brando.CodeEditor': CodeEditorHook(app),
    'Brando.CommandPalette': CommandPaletteHook(app),
    'Brando.ShortcutSheet': ShortcutSheetHook(app),
    'Brando.ColorPicker': ColorPickerHook(app),
    'Brando.ConfirmClick': ConfirmClickHook(app),
    'Brando.DatePicker': DatePickerHook(app),
    'Brando.DetachedForm': DetachedFormHook(app),
    'Brando.DateTimePicker': DateTimePickerHook(app),
    'Brando.FieldBase': FieldBaseHook(app),
    'Brando.FloatingDropdown': FloatingDropdownHook(app),
    'Brando.FocalPoint': FocalPointHook(app),
    'Brando.Form': FormHook(app),
    'Brando.DraftPayload': DraftPayload,
    'Brando.GalleryTextEditor': GalleryTextEditorHook(app),
    'Brando.GalleryView': GalleryViewHook(app),
    'Brando.ImageEditor': ImageEditorHook(app),
    'Brando.ImagePickerGrid': ImagePickerGridHook(app),
    'Brando.Listing': ListingHook(app),
    'Brando.ImpactPages': ImpactPages,
    'Brando.ImpactVisual': ImpactVisualHook(),
    'Brando.LivePreview': LivePreviewHook(app),
    'Brando.FrontendEditBridge': FrontendEditBridgeHook(app),
    'Brando.MapURLParser': MapURLParserHook(app),
    'Brando.Modal': ModalHook(app),
    'Brando.MultiSelectPicker': MultiSelectPickerHook(app),
    'Brando.Passkey': PasskeyHook(app),
    'Brando.WebhookSecret': WebhookSecretHook(app),
    'Brando.CopyText': CopyTextHook(app),
    'Brando.BlockSlot': BlockSlotHook(app),
    'Brando.MuxUploader': MuxUploaderHook(app),
    'Brando.BunnyUploader': BunnyUploaderHook(app),
    'Brando.CloudflareUploader': CloudflareUploaderHook(app),
    'Brando.VimeoUploader': VimeoUploaderHook(app),
    'Brando.Navigation': NavigationHook(app),
    'Brando.NoteComposer': NoteComposerHook(app),
    'Brando.PublishClosestInput': PublishClosestInputHook(app),
    'Brando.PublishInput': PublishInputHook(app),
    'Brando.PreviewChoices': PreviewChoicesHook(app),
    'Brando.RememberScrollPosition': RememberScrollPositionHook(app),
    'Brando.SelectFilter': SelectFilterHook(app),
    'Brando.Scheduler': SchedulerHook(app),
    'Brando.Slug': SlugHook(app),
    'Brando.Sortable': SortableHook(app),
    'Brando.SortableInputsFor': SortableInputsForHook(app),
    'Brando.SortableAssocs': SortableAssocsHook(app),
    'Brando.SortableBlocks': SortableBlocksHook(app),
    'Brando.SortableEmbeds': SortableEmbedsHook(app),
    'Brando.SubFormSortable': SubFormSortableHook(app),
    'Brando.TableRows': TableRowsHook(app),
    'Brando.TenantSwitcher': TenantSwitcherHook(app),
    'Brando.StringList': StringListHook(app),
    'Brando.StructuredData': StructuredDataHook(app),
    'Brando.Submit': SubmitHook(app),
    'Brando.SVGDrop': SVGDropHook(app),
    'Brando.TipTap': TipTapHook(app),
    'Brando.TransformerFields': TransformerFieldsHook(app),
    'Brando.TransformerSortable': TransformerSortableHook(app),
    'Brando.TransformerUploader': TransformerUploaderHook(app),
    'Brando.MediaDrop': MediaDropHook(app),
    'Brando.UploadManager': UploadManagerHook(app),
    'Brando.UploadTrigger': UploadTriggerHook(app),
    'Brando.VarLayout': VarLayoutHook(app),
    'Brando.VideoPickerGrid': VideoPickerGridHook(app),
    'Brando.VideoDimensions': VideoDimensionsHook(app),
    'Brando.VideoURLParser': VideoURLParserHook(app),
    'Brando.VideoPlayer': VideoPlayerHook(app),
  }
}
