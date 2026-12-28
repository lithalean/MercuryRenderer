//
//  RendererError.swift
//  MercuryRenderer
//
//  Errors thrown while creating GPU objects.
//

public enum RendererError: Error, Sendable {
    case initializationFailed(String)
    case shaderCreationFailed(String)
    case bufferCreationFailed(String)
    case pipelineCreationFailed(String)
}
